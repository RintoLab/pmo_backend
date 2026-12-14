defmodule RintoPMO.EventBus.BotChannel do
  @moduledoc "Sends a card to the registered bot binding, never a fallback."
  @behaviour RintoPMO.EventBus.Channel

  alias RintoPMO.EventBus.{
    ApprovalCards,
    ApprovalRevision,
    GiteaCard,
    GiteaLinks,
    KnowledgeCard,
    Target
  }

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Feishu, Tokens}
  alias RintoPMO.Repo

  @knowledge_types RintoPMO.EventBus.knowledge_types()

  @impl true
  def send_event(target_id, delivery_id, %{source: "pmo", type: type} = event)
      when type in @knowledge_types do
    send_card(target_id, delivery_id, fn -> KnowledgeCard.render(event, delivery_id) end)
  end

  def send_event(target_id, delivery_id, %{
        source: "external/multica",
        type: "agent.notification",
        payload: %{"card" => card}
      })
      when is_map(card) do
    send_card(target_id, delivery_id, fn -> {:ok, card} end)
  end

  def send_event(target_id, delivery_id, event) do
    target = Repo.get!(Target, target_id)

    with {:ok, card} <- card(event),
         {:ok, token} <- Tokens.get(target.bot_id),
         {:ok, bot} <- Notify.bot(target.bot_id),
         true <-
           bot.secret_plaintext and bot.state == "ready" and
             bot.binding_version == target.binding_version do
      case Feishu.send_message(bot, %{id: delivery_id, payload: card}, token) do
        :token_invalid -> refresh(bot, token)
        result -> outcome(result)
      end
    else
      error -> outcome(error)
    end
  end

  defp send_card(target_id, delivery_id, render) do
    with {:ok, bot} <- ready_binding(target_id),
         {:ok, token} <- Tokens.get(bot.id),
         {:ok, bot} <- ready_binding(target_id),
         {:ok, card} <- render.() do
      case Feishu.send_card(bot, delivery_id, card, token) do
        {:token_invalid, _detail} -> refresh(bot, token)
        {result, _detail} -> outcome(result)
      end
    else
      error -> outcome(error)
    end
  end

  def binding_ready?(target_id), do: match?({:ok, _bot}, ready_binding(target_id))

  def send_approval(card, event, type) do
    with {:ok, bot, token} <- approval_binding(card),
         {:ok, _id, revision} <- ApprovalRevision.candidate(event, type),
         true <-
           revision.revision_id == card.revision_id and ApprovalRevision.reviewable?(revision) do
      rendered =
        KnowledgeCard.render_approval(
          type,
          revision,
          {:pending, event, card.delivery_id, card.kind}
        )

      result = Feishu.send_card(bot, card.delivery_id, rendered, token)
      result |> card_result(bot, token) |> approval_send_result()
    else
      false -> {:skipped, "approval_not_reviewable"}
      {:error, reason} -> {:skipped, reason}
      {:retry, reason, wait, false} -> {:retry, reason, wait}
      {:rejected, reason} -> {:rejected, reason}
    end
  end

  defp approval_send_result({:ok, detail}) do
    if ApprovalCards.valid_message?(detail["message_id"]),
      do: {:sent, detail},
      else: {:unknown, "invalid_message_id"}
  end

  defp approval_send_result({{:retry, reason, _wait, true}, _detail}), do: {:unknown, reason}
  defp approval_send_result({{:retry, reason, wait, false}, _detail}), do: {:retry, reason, wait}
  defp approval_send_result({{:rejected, reason}, _detail}), do: {:rejected, reason}

  def patch_approval(card, rendered) do
    case approval_binding(card) do
      {:ok, bot, token} ->
        bot
        |> Feishu.update_card(card.message_id, rendered, token)
        |> card_result(bot, token)
        |> elem(0)

      error ->
        error
    end
  end

  defp approval_binding(card) do
    with {:ok, bot} <- original_binding(card),
         {:ok, token} <- Tokens.get(bot.id),
         {:ok, bot} <- original_binding(card) do
      {:ok, bot, token}
    else
      :revoked -> {:rejected, "target_revoked"}
      {:retry, reason, wait, _} -> {:retry, reason, wait, false}
      {:failed, reason} -> {:rejected, reason}
    end
  end

  defp original_binding(card) do
    case ready_binding(card.target_id) do
      {:ok, %{id: id, binding_version: version} = bot}
      when id == card.bot_id and version == card.binding_version ->
        {:ok, bot}

      _ ->
        :revoked
    end
  end

  def deliver_gitea(work) do
    target_id = work.delivery.target_id

    with {:ok, bot} <- ready_binding(target_id),
         {:ok, token} <- Tokens.get(bot.id),
         {:ok, bot} <- ready_binding(target_id) do
      context = GiteaLinks.recheck(work.context, work.inbound_id, work.browser_base)
      rendered = GiteaCard.render(work.payload, context)

      result =
        if work.operation == "patch",
          do: Feishu.update_card(bot, work.message_id, rendered, token),
          else: Feishu.send_card(bot, work.delivery.id, rendered, token)

      card_result(result, bot, token)
    else
      :revoked -> {:revoked, %{}}
      {:retry, reason, wait, _} -> {{:retry, reason, wait, false}, %{}}
      {:failed, reason} -> {{:rejected, reason}, %{}}
    end
  end

  defp ready_binding(target_id) do
    with %Target{channel: "feishu", enabled: true, current: true} = target <-
           Repo.get(Target, target_id),
         {:ok, bot} <- Notify.bot(target.bot_id),
         true <-
           bot.secret_plaintext and bot.state == "ready" and
             bot.binding_version == target.binding_version do
      {:ok, bot}
    else
      _unavailable -> :revoked
    end
  end

  defp card_result({{:sent, id}, detail}, _bot, _token),
    do: {:ok, Map.put(detail, "message_id", id)}

  defp card_result({:token_invalid, detail}, bot, token) do
    case Tokens.get(bot.id, token) do
      {:ok, _refreshed} -> {{:retry, "feishu_token_refreshed", 0, false}, detail}
      {:retry, reason, wait, _} -> {{:retry, reason, wait, false}, detail}
      {:failed, reason} -> {{:rejected, reason}, detail}
    end
  end

  defp card_result({{:failed, reason}, detail}, _bot, _token), do: {{:rejected, reason}, detail}
  defp card_result({{:retry, _, _, _} = retry, detail}, _bot, _token), do: {retry, detail}

  defp refresh(bot, token) do
    case Tokens.get(bot.id, token) do
      {:ok, _} -> {:error, :temporary}
      error -> outcome(error)
    end
  end

  defp outcome({:sent, id}), do: {:observed, :ok, %{"message_id" => id}}
  defp outcome({:retry, _, _, true}), do: {:error, :unknown}
  defp outcome({:retry, _, _, false}), do: {:error, :temporary}
  defp outcome(_), do: {:error, :rejected}

  defp card(%{type: "document.created", payload: %{"document_id" => id}}),
    do: informational("文档已创建", id)

  defp card(%{type: "document.published", payload: %{"document_id" => id, "result" => result}}),
    do: informational("文档发布操作完成", "#{id} · #{result}")

  # Resource exploration is a notice, not a knowledge approval card. Leave
  # the user's guidance and the selected executor on the structured route.
  defp card(%{
         source: "pmo",
         type: "fact.resource_exploration_requested",
         payload: %{"resource_id" => id}
       }),
       do: informational("探索请求已提交", "事实 · #{id}")

  defp card(%{
         source: "pmo",
         type: "habit.resource_exploration_requested",
         payload: %{"resource_id" => id}
       }),
       do: informational("探索请求已提交", "习惯 · #{id}")

  defp card(%{type: "conversation.stage_completed", payload: p}) do
    %{"type" => kind, "id" => id} = p["context"]

    body =
      Enum.join(
        Enum.reject(["#{kind} #{id} · #{p["agent_id"]} 本轮说完了", p["summary"]], &(&1 in [nil, ""])),
        "\n"
      )

    informational("阶段性对话完成", body)
  end

  defp card(%{type: type, payload: p})
       when type in ["gitea.workflow_run.started", "gitea.workflow_run.completed"] do
    status = gitea_status(p["status"])

    informational(
      "Gitea Actions · #{status}",
      "仓库：#{p["repository"]}\n工作流：#{p["workflow"]}\n运行：#{p["run_id"]}"
    )
  end

  defp card(_), do: {:error, :unknown_type}

  defp gitea_status("in_progress"), do: "已开始"
  defp gitea_status("success"), do: "成功"
  defp gitea_status("failure"), do: "失败"
  defp gitea_status("cancelled"), do: "已取消"
  defp gitea_status("skipped"), do: "已跳过"

  defp informational(title, body), do: {:ok, %{"title" => title, "body" => body}}
end
