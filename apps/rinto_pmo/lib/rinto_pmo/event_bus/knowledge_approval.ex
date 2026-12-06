defmodule RintoPMO.EventBus.KnowledgeApproval do
  @moduledoc """
  Handles callbacks from the private Feishu listener for a known bot. The
  original message ID comes from the SDK event context, not the card value.
  """

  use RintoPMO, :context

  alias RintoPMO.Actors

  alias RintoPMO.EventBus.{
    Attempt,
    Delivery,
    FactCardAction,
    Instance,
    KnowledgeCard,
    Receipt,
    Target
  }

  alias RintoPMO.Knowledge.{Facts, HabitManagement, Input, Skills}
  alias RintoPMO.Notify.Bot

  @fact_fields [id: :id, revision_id: :id, expected_current_revision_id: {:nullable, :id}]
  @sequence_fields [id: :id, expected_content_seq: {:integer, 1..9_007_199_254_740_991}]
  @fact_actions %{
    "confirm" => :fact_confirm,
    "reject" => :fact_reject,
    "explorations" => :fact_explore
  }

  def handle(bot_id, %{"message_id" => message, "value" => value} = callback)
      when is_binary(message) and byte_size(message) in 1..256 do
    with true <- Regex.match?(~r/\A[\x21-\x7e]+\z/, message),
         {:ok, mode, delivery} <- scope(value),
         %{} = event <- Repo.one(delivered_card(bot_id, delivery, message, mode)) do
      run(mode, event, value, callback["form_value"], {bot_id, delivery, message})
    else
      _invalid -> toast(:error, "无法核验此卡片操作，请查看修订状态。")
    end
  end

  def handle(_bot_id, _callback), do: result(nil, :unauthorized)

  defp scope(%{"kind" => kind, "delivery_id" => delivery}) when byte_size(delivery) == 36 do
    with {:ok, id} <- Ecto.UUID.cast(delivery),
         {:ok, mode} <-
           Map.fetch(%{"knowledge_confirm" => :legacy, "fact_card_action" => :fact}, kind) do
      {:ok, mode, id}
    end
  end

  defp scope(_value), do: :error

  defp run(:legacy, event, value, _form, {bot_id, _delivery, _message}) do
    with {:ok, operation, params} <- KnowledgeCard.action(event),
         true <- Atom.to_string(operation) == value["operation"] and params === value["params"],
         {:ok, attrs} <- parse_target(params, fields(operation)) do
      audit = %{actor_id: nil, channel: "feishu_bot", channel_subject: bot_id}
      result(:legacy, execute(operation, attrs, audit))
    else
      _invalid -> result(:legacy, :unauthorized)
    end
  end

  defp run(:fact, event, value, form, {_bot_id, delivery, message}) do
    with {:ok, operation} <- Map.fetch(@fact_actions, value["action"]),
         {:ok, params} <- FactCardAction.candidate(event),
         {:ok, attrs} <- parse_target(params, @fact_fields),
         {:ok, owner} <- Actors.get_unique_human() do
      audit = %{actor_id: owner.id, channel: "feishu_card_single_owner", channel_subject: message}
      result(operation, execute_fact(operation, attrs, audit, delivery, form))
    else
      _invalid -> result(:fact, :unauthorized)
    end
  end

  defp fields(:fact_confirm), do: @fact_fields
  defp fields(operation) when operation in [:habit_confirm, :skill_confirm], do: @sequence_fields

  defp parse_target(params, fields) do
    # Read only the known keys, with no atom conversion of callback input.
    attrs =
      for {key, _spec} <- fields,
          {:ok, field} <- [Map.fetch(params, Atom.to_string(key))],
          into: %{},
          do: {key, field}

    Input.parse(attrs, fields)
  end

  defp execute_fact(:fact_explore, attrs, audit, delivery, form) do
    question = if is_map(form), do: form["question"]

    with {:ok, input} <- Input.parse(%{question: question}, question: {:nonblank, 8_192}) do
      attrs
      |> Map.take([:id, :revision_id])
      |> Map.merge(input)
      |> Map.put(:request_id, "feishu-card:" <> delivery)
      |> Facts.request_exploration(audit)
    end
  end

  defp execute_fact(:fact_reject, attrs, audit, _delivery, _form),
    do: Facts.reject(Map.take(attrs, [:id, :revision_id]), audit)

  defp execute_fact(:fact_confirm, attrs, audit, _delivery, _form),
    do: Facts.confirm(attrs, audit)

  defp execute(:fact_confirm, attrs, audit), do: Facts.confirm(attrs, audit)
  defp execute(:habit_confirm, attrs, audit), do: HabitManagement.confirm(attrs, audit)
  defp execute(:skill_confirm, attrs, audit), do: Skills.confirm(attrs, audit)

  defp result(:legacy, {:ok, %{status: "confirmed"}}), do: toast(:success, "已确认此版本。")

  defp result(:legacy, {:ok, %{status: "already_confirmed"}}),
    do: toast(:info, "此版本此前已确认，无需重复操作。")

  defp result(:fact_confirm, {:ok, %{status: "confirmed"}}), do: toast(:success, "已审批通过此修订。")

  defp result(:fact_confirm, {:ok, %{status: "already_confirmed"}}),
    do: toast(:info, "此修订此前已通过，无需重复操作。")

  defp result(:fact_reject, {:ok, %{status: "rejected"}}), do: toast(:success, "此修订已拒绝。")

  defp result(:fact_explore, {:ok, %{"exploration_request_id" => _id}}),
    do: toast(:success, "已发起探索；仍可继续审批。")

  defp result(:fact_explore, {:error, :validation_error, _}),
    do: toast(:error, "请填写非空调查问题（最多 8192 字节）。")

  defp result(_operation, {:error, :request_id_conflict}),
    do: toast(:warning, "此卡已发起探索，请查看修订状态。")

  defp result(:legacy, {:error, {code, _}})
       when code in [
              :knowledge_content_conflict,
              :fact_revision_conflict,
              :habit_revision_conflict
            ],
       do: toast(:warning, "此版本无法确认，请刷新知识库后重新核对。")

  defp result(_operation, {:error, {:fact_revision_conflict, _}}),
    do: toast(:warning, "此修订已不可操作，请查看修订状态。")

  defp result(_operation, {:error, code}) when code in [:not_found, :fact_archived],
    do: toast(:warning, "此修订已不可操作，请查看修订状态。")

  defp result(_operation, :unauthorized), do: toast(:error, "无法核验此卡片操作，请查看修订状态。")

  defp result(_operation, _unknown),
    do: toast(:warning, "未取得操作结果，请查看修订状态后重试。")

  defp toast(type, content), do: %{type: Atom.to_string(type), content: content}

  defp delivered_card(bot_id, delivery, message, mode) do
    query =
      from d in delivered_message(delivery, message),
        join: target in Target,
        on: target.id == d.target_id,
        join: bot in Bot,
        on: bot.id == target.bot_id,
        join: i in Instance,
        on: i.id == d.instance_id,
        join: receipt in Receipt,
        on: receipt.id == i.receipt_id,
        where: target.channel == "feishu" and bot.id == ^bot_id,
        where: bot.state == "ready" and is_nil(bot.deleted_at) and receipt.source == "pmo",
        select: map(receipt, [:type, :payload])

    # Legacy confirmation cards also bind to the current recipient binding.
    if mode == :legacy do
      where(
        query,
        [_d, _attempt, target, bot],
        target.enabled and target.current and bot.binding_version == target.binding_version
      )
    else
      query
    end
  end

  defp delivered_message(delivery, message) do
    from d in Delivery,
      join: a in Attempt,
      on: a.delivery_id == d.id and a.number == d.attempts,
      where: d.id == ^delivery and d.channel == "feishu" and d.outcome == "succeeded",
      where: a.state == "succeeded" and fragment("?->>'message_id' = ?", a.detail, ^message)
  end
end
