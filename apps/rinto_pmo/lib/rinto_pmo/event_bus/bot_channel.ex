defmodule RintoPMO.EventBus.BotChannel do
  @moduledoc "Sends an informational card to the registered bot binding, never a fallback."
  @behaviour RintoPMO.EventBus.Channel

  alias RintoPMO.EventBus.Target
  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Feishu, Tokens}
  alias RintoPMO.Repo

  @impl true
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
