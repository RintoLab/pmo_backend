defmodule RintoPMO.EventBus.BotChannel do
  @moduledoc "Sends a navigation-only card to the registered bot binding, never a fallback."
  @behaviour RintoPMO.EventBus.Channel
  alias RintoPMO.EventBus.{Gitea, Target}
  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Feishu, Tokens}
  alias RintoPMO.Repo

  @impl true
  def send_event(target_id, delivery_id, event) do
    target = Repo.get!(Target, target_id)

    with true <- Notify.config(:enabled, false),
         {:ok, card} <- card(event),
         {:ok, token} <- Tokens.get(target.bot_id),
         {:ok, bot} <- Notify.bot(target.bot_id),
         true <- bot.state == "ready" and bot.binding_version == target.binding_version do
      case Feishu.send_message(bot, %{id: delivery_id, payload: card}, token) do
        :token_invalid -> refresh(bot, token)
        result -> outcome(result)
      end
    else
      false -> {:error, :rejected}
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
    do: navigation("文档已创建", id, "打开文档", "document", id)

  defp card(%{type: "document.published", payload: %{"document_id" => id, "result" => result}}),
    do: navigation("文档发布操作完成", "#{id} · #{result}", "打开文档", "document", id)

  defp card(%{type: "conversation.stage_completed", payload: p}) do
    %{"type" => kind, "id" => id} = p["context"]

    body =
      Enum.join(
        Enum.reject(["#{kind} #{id} · #{p["agent_id"]} 本轮说完了", p["summary"]], &(&1 in [nil, ""])),
        "\n"
      )

    navigation("阶段性对话完成", body, "打开原会话", kind, id)
  end

  defp card(%{type: type, payload: p})
       when type in ["gitea.workflow_run.started", "gitea.workflow_run.completed"] do
    with {:ok, url} <- gitea_run_url(p) do
      status = gitea_status(p["status"])

      {:ok,
       %{
         "title" => "Gitea Actions · #{status}",
         "body" => "仓库：#{p["repository"]}\n工作流：#{p["workflow"]}",
         "link" => %{"label" => "打开运行", "url" => url}
       }}
    end
  end

  defp card(_), do: {:error, :unknown_type}

  defp gitea_status("in_progress"), do: "已开始"
  defp gitea_status("success"), do: "成功"
  defp gitea_status("failure"), do: "失败"
  defp gitea_status("cancelled"), do: "已取消"
  defp gitea_status("skipped"), do: "已跳过"

  defp gitea_run_url(%{"repository" => repo, "run_id" => id}) do
    with {:ok, parts} <- Gitea.repository_parts(repo),
         base when is_binary(base) <- Application.fetch_env!(:rinto_pmo, :event_links)["gitea"],
         {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil}}
         when is_binary(host) and host != "" <- URI.new(base) do
      slug = Enum.map_join(parts, "/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))
      {:ok, "#{String.trim_trailing(base, "/")}/#{slug}/actions/runs/#{id}"}
    else
      _ -> {:error, :link_unconfigured}
    end
  end

  defp navigation(title, body, label, kind, id) do
    with prefix when is_binary(prefix) <- Application.fetch_env!(:rinto_pmo, :event_links)[kind],
         {:ok, %URI{scheme: "https", userinfo: nil, host: host}}
         when is_binary(host) and host != "" <- URI.new(prefix) do
      url = prefix <> URI.encode(id, &URI.char_unreserved?/1)
      {:ok, %{"title" => title, "body" => body, "link" => %{"label" => label, "url" => url}}}
    else
      _ -> {:error, :link_unconfigured}
    end
  end
end
