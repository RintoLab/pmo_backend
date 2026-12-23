defmodule RintoPMO.EventBus.KnowledgeApproval do
  @moduledoc """
  Handles callbacks from the private Feishu listener for a known bot. The
  original message ID comes from the SDK event context, not the card value.
  """

  use RintoPMO, :context

  alias RintoPMO.Actors
  alias RintoPMO.Actors.Actor

  alias RintoPMO.EventBus.{
    ApprovalCard,
    ApprovalRevision,
    Attempt,
    Delivery,
    FactCardAction,
    Instance,
    KnowledgeCard,
    Receipt,
    Target
  }

  alias RintoPMO.Knowledge.{Approval, Input, RevisionWrites, Skills}
  alias RintoPMO.Notify.Bot

  @fact_fields [id: :id, revision_id: :id, expected_current_revision_id: {:nullable, :id}]
  @sequence_fields [id: :id, expected_content_seq: {:integer, 1..9_007_199_254_740_991}]
  @modes %{
    "knowledge_confirm" => :legacy,
    "fact_card_action" => :fact,
    "habit_card_action" => :habit
  }
  @actions %{"confirm" => :confirm, "reject" => :reject, "explorations" => :explore}

  def handle(bot_id, %{"message_id" => message, "value" => value} = callback)
      when is_binary(message) and byte_size(message) in 1..256 do
    with true <- Regex.match?(~r/\A[\x21-\x7e]+\z/, message),
         {:ok, mode, delivery} <- scope(value),
         %{} = original <- Repo.one(delivered_card(bot_id, delivery, message, mode)) do
      run(mode, original, value, callback["form_value"], {bot_id, delivery, message})
    else
      _invalid -> toast(:error, "无法核验此卡片操作，请查看修订状态。")
    end
  end

  def handle(_bot_id, _callback), do: result(nil, :unauthorized)

  defp scope(%{"kind" => kind, "delivery_id" => delivery}) when byte_size(delivery) == 36 do
    with {:ok, id} <- Ecto.UUID.cast(delivery),
         {:ok, mode} <- Map.fetch(@modes, kind) do
      {:ok, mode, id}
    end
  end

  defp scope(_value), do: :error

  defp run(:legacy, original, value, _form, {bot_id, _delivery, _message} = locator) do
    audit = %{actor_id: nil, channel: "feishu_bot", channel_subject: bot_id}

    case legacy_target(original, value) do
      {:ok, :skill_confirm, attrs} ->
        result(:legacy, Skills.confirm(attrs, audit))

      {:ok, operation, _attrs} ->
        answer =
          card_decision(:legacy, locator, original.target_id, nil, fn verified ->
            verified_legacy_decision(verified, value, operation, audit)
          end)

        result(:legacy, answer)

      _invalid ->
        result(:legacy, :unauthorized)
    end
  end

  defp run(type, original, value, form, {_bot_id, delivery, message} = locator) do
    with {:ok, operation} <- Map.fetch(@actions, value["action"]),
         {:ok, owner} <- Actors.get_unique_human() do
      audit = %{actor_id: owner.id, channel: "feishu_card_single_owner", channel_subject: message}
      context = {locator, delivery, form, audit}
      result(operation, run_revision(type, operation, original, context))
    else
      _invalid -> result(type, :unauthorized)
    end
  end

  defp run_revision(type, :explore, original, {_locator, delivery, form, audit}) do
    with {:ok, attrs} <- review_target(type, original),
         do: execute_explore(type, attrs, audit, delivery, form)
  end

  defp run_revision(type, action, original, {locator, _delivery, _form, audit}) do
    card_decision(type, locator, original.target_id, audit.actor_id, fn verified ->
      case review_target(type, verified) do
        {:ok, attrs} -> decide_review(type, action, attrs, audit)
        _invalid -> {:error, :unauthorized}
      end
    end)
  end

  defp verified_legacy_decision(verified, value, operation, audit) do
    case legacy_target(verified, value) do
      {:ok, ^operation, attrs} -> decide_legacy(operation, attrs, audit)
      _invalid -> {:error, :unauthorized}
    end
  end

  defp legacy_target(%{event: event}, value) do
    with {:ok, operation, params} <- KnowledgeCard.action(event),
         true <- Atom.to_string(operation) == value["operation"] and params === value["params"],
         {:ok, attrs} <- parse_target(params, fields(operation)) do
      {:ok, operation, attrs}
    end
  end

  defp card_decision(mode, {bot, _delivery, _message} = locator, target, owner, decide) do
    result =
      Repo.transact(fn ->
        with true <- lock_owner(owner),
             ^bot <- Repo.one(from b in Bot, where: b.id == ^bot, select: b.id, lock: "FOR SHARE"),
             ^target <-
               Repo.one(from t in Target, where: t.id == ^target, select: t.id, lock: "FOR SHARE"),
             {:ok, original} <- verify_original(mode, locator, target, owner) do
          decide.(original)
        else
          _lost -> {:error, :unauthorized}
        end
      end)

    case result do
      {:ok, {outcome, receipt}} ->
        case verify_original(mode, locator, target, owner) do
          {:ok, _} -> {:ok, receipt}
          _lost when outcome == :changed -> {:ok, %{result: "committed"}}
          _lost -> {:error, :unauthorized}
        end

      error ->
        error
    end
  end

  defp lock_owner(nil), do: true

  defp lock_owner(id) do
    Repo.one(
      from a in Actor,
        where: a.id == ^id and a.source == :human,
        select: a.id,
        lock: "FOR SHARE"
    ) == id
  end

  defp verify_original(mode, {bot, delivery, message}, target, owner) do
    # Terminal successful deliveries cannot be retried or re-targeted. Read
    # their evidence under the mutable Bot/Target locks, not in reverse order.
    with true <- owner_current?(owner),
         %{target_id: ^target} = original <-
           Repo.one(delivered_card(bot, delivery, message, mode)) do
      {:ok, original}
    else
      _lost -> {:error, :unauthorized}
    end
  end

  defp owner_current?(nil), do: true
  defp owner_current?(owner), do: match?({:ok, %{id: ^owner}}, Actors.get_unique_human())

  defp review_target(:fact, %{event: event}) do
    with {:ok, params} <- FactCardAction.candidate(event), do: parse_target(params, @fact_fields)
  end

  defp review_target(:habit, %{event: event, card: card}) do
    with {:ok, id, revision} <- ApprovalRevision.candidate(event, :habit),
         true <- card.resource_id == id and card.revision_id == revision.revision_id do
      {:ok,
       %{
         id: id,
         revision_id: revision.revision_id,
         expected_current_revision_id: revision.base_revision_id
       }}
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

  defp execute_explore(type, attrs, audit, delivery, form) do
    question = if is_map(form), do: form["question"]

    with {:ok, input} <- Input.parse(%{question: question}, question: {:nonblank, 8_192}) do
      legacy_key = "feishu-card:" <> delivery
      digest = :sha256 |> :crypto.hash(question) |> Base.encode16(case: :lower)

      request =
        attrs
        |> Map.take([:id, :revision_id])
        |> Map.merge(input)
        |> Map.put(:request_id, legacy_key <> ":" <> digest)

      RevisionWrites.request_card_exploration(type, request, audit, legacy_key)
    end
  end

  defp decide_review(type, :confirm, attrs, audit),
    do: Approval.decide(type, :confirm, attrs, audit)

  defp decide_review(type, :reject, attrs, audit),
    do: Approval.decide(type, :reject, Map.take(attrs, [:id, :revision_id]), audit)

  defp decide_legacy(:fact_confirm, attrs, audit),
    do: Approval.decide(:fact, :confirm, attrs, audit)

  defp decide_legacy(:habit_confirm, attrs, audit),
    do: Approval.decide_habit_sequence(attrs, audit)

  defp result(operation, {:ok, %{status: "already_processed"}})
       when operation in [:legacy, :confirm, :reject],
       do: toast(:info, "此操作已处理，无需重复操作。")

  defp result(operation, {:ok, %{result: "committed"}})
       when operation in [:legacy, :confirm, :reject],
       do: toast(:success, "操作已提交；当前无法查看详情。")

  defp result(:legacy, {:ok, %{status: "confirmed"}}), do: toast(:success, "已确认此版本。")

  defp result(:legacy, {:ok, %{status: "already_confirmed"}}),
    do: toast(:info, "此版本此前已确认，无需重复操作。")

  defp result(:confirm, {:ok, %{status: "confirmed"}}), do: toast(:success, "已审批通过此修订。")

  defp result(:confirm, {:ok, %{status: "already_confirmed"}}),
    do: toast(:info, "此修订此前已通过，无需重复操作。")

  defp result(:reject, {:ok, %{status: "rejected"}}), do: toast(:success, "此修订已拒绝。")

  defp result(:explore, {:ok, {:created, %{"exploration_request_id" => _id}}}),
    do: toast(:success, "已提交探索问题，仍可审批。")

  defp result(:explore, {:ok, {:replayed, %{"exploration_request_id" => _id}}}),
    do: toast(:info, "这个问题已提交。")

  defp result(:explore, {:error, :validation_error, _}),
    do: toast(:error, "请填写非空调查问题（最多 8192 字节）。")

  defp result(:legacy, {:error, {:knowledge_content_conflict, _seq}}),
    do: result(:legacy, {:error, :knowledge_content_conflict})

  defp result(:legacy, {:error, code})
       when code in [
              :knowledge_content_conflict,
              :fact_revision_conflict,
              :habit_revision_conflict
            ],
       do: toast(:warning, "此版本无法确认，请刷新知识库后重新核对。")

  defp result(:explore, {:error, {code, _}}), do: result(:explore, {:error, code})

  defp result(_operation, {:error, code})
       when code in [:fact_revision_conflict, :habit_revision_conflict],
       do: toast(:warning, "此修订已不可操作，请查看修订状态。")

  defp result(_operation, {:error, code})
       when code in [:not_found, :fact_archived, :habit_archived],
       do: toast(:warning, "此修订已不可操作，请查看修订状态。")

  defp result(_operation, reason) when reason in [:unauthorized, {:error, :unauthorized}],
    do: toast(:error, "无法核验此卡片操作，请查看修订状态。")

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
        left_join: card in ApprovalCard,
        on: card.delivery_id == d.id,
        where: target.channel == "feishu" and bot.id == ^bot_id,
        where: bot.state == "ready" and is_nil(bot.deleted_at) and receipt.source == "pmo",
        select: %{event: map(receipt, [:type, :payload]), card: card, target_id: target.id}

    verify_binding(query, mode, message)
  end

  # Fact's existing callback contract doesn't require an association or a
  # current binding. Keep that compatibility separate from Habit.
  defp verify_binding(query, :fact, _message), do: query

  defp verify_binding(query, :legacy, _message) do
    where(
      current_binding(query),
      [..., card],
      is_nil(card.id) or card.kind in ["habit_confirm", "fact_review"]
    )
  end

  defp verify_binding(query, :habit, message) do
    where(
      current_binding(query),
      [_d, _attempt, target, bot, ..., card],
      card.kind == "habit_review" and card.resource_type == "habit" and
        card.message_id == ^message and card.target_id == target.id and
        card.bot_id == bot.id and card.binding_version == target.binding_version
    )
  end

  defp current_binding(query) do
    where(
      query,
      [_d, _attempt, target, bot],
      target.enabled and target.current and bot.binding_version == target.binding_version
    )
  end

  defp delivered_message(delivery, message) do
    from d in Delivery,
      join: a in Attempt,
      on: a.delivery_id == d.id and a.number == d.attempts,
      where: d.id == ^delivery and d.channel == "feishu" and d.outcome == "succeeded",
      where: a.state == "succeeded" and fragment("?->>'message_id' = ?", a.detail, ^message)
  end
end
