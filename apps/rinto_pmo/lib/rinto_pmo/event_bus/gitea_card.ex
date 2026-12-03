defmodule RintoPMO.EventBus.GiteaCard do
  @moduledoc false

  @statuses %{
    "in_progress" => {"blue", "◷", "已开始"},
    "success" => {"green", "✓", "成功"},
    "failure" => {"red", "✕", "失败"},
    "cancelled" => {"orange", "⊖", "已取消"},
    "skipped" => {"grey", "↠", "已跳过"}
  }

  def render(payload, context) do
    {color, icon, label} = Map.fetch!(@statuses, payload["status"])
    links = Map.get(context, "links", %{})
    title = context["display_title"]

    rows = [
      row("仓库", payload["repository"], links["repository"]),
      commit(context, links["commit"]),
      prs(context, links["pr"]),
      run(payload, context, links["run"]),
      row("触发", join([context["event"], context["sender_login"]])),
      time(context)
    ]

    %{
      config: %{update_multi: true},
      header: %{title: plain("GITEA ACTIONS · #{icon} #{label}"), template: color},
      elements:
        Enum.reject([text(title || payload["workflow"]), subtitle(title, payload)], &is_nil/1) ++
          [columns("grey", [column(Enum.reject(rows, &is_nil/1))]), actions(links)]
    }
  end

  defp subtitle(nil, _payload), do: nil
  defp subtitle(title, %{"workflow" => title}), do: nil
  defp subtitle(_title, payload), do: row("工作流", payload["workflow"])

  defp commit(%{"head_sha" => sha} = context, url),
    do: row("提交", String.slice(sha, 0, 7), url, context["head_branch"])

  defp commit(_context, _url), do: nil

  defp prs(%{"prs" => [number]}, url), do: row("PR", "##{number}", url)

  defp prs(%{"prs" => numbers}, _url) do
    values = numbers |> Enum.take(3) |> Enum.map_join(" ", &"##{&1}")
    overflow = if length(numbers) > 3, do: "，共 #{length(numbers)} 个", else: ""
    row("PR", values <> overflow)
  end

  defp prs(_context, _url), do: nil

  defp run(payload, context, url) do
    id = "ID #{payload["run_id"]}"
    attempt = if payload["run_attempt"] > 0, do: "第 #{payload["run_attempt"]} 次尝试"

    if number = context["run_number"] do
      row("运行", "##{number}", url, join([id, attempt]))
    else
      row("运行", id, url, attempt)
    end
  end

  defp time(%{"started_at" => value} = context) do
    {:ok, start, _offset} = DateTime.from_iso8601(value)
    label = start |> DateTime.add(8, :hour) |> Calendar.strftime("%Y-%m-%d %H:%M UTC+08:00")
    row("时间", join([label, duration(start, context["completed_at"])]))
  end

  defp time(_context), do: nil

  defp duration(start, value) when is_binary(value) do
    {:ok, ending, _offset} = DateTime.from_iso8601(value)

    case DateTime.diff(ending, start, :microsecond) do
      micros when micros < 0 -> nil
      0 -> "耗时 0 秒"
      micros when micros < 1_000_000 -> "耗时不足 1 秒"
      micros -> "耗时 " <> duration_seconds(div(micros, 1_000_000))
    end
  end

  defp duration(_start, _value), do: nil

  defp duration_seconds(seconds) when seconds >= 3600,
    do: "#{div(seconds, 3600)} 时 #{div(rem(seconds, 3600), 60)} 分 #{rem(seconds, 60)} 秒"

  defp duration_seconds(seconds), do: "#{div(seconds, 60)} 分 #{rem(seconds, 60)} 秒"

  defp row(label, value, url \\ nil, tail \\ nil)
  defp row(_label, nil, _url, _tail), do: nil
  defp row(label, value, nil, tail), do: text("#{label}：#{join([value, tail])}")

  defp row(label, value, url, tail) do
    content = "#{label}：[#{literal(value)}](#{url})"
    closing = if tail, do: " · " <> literal(tail), else: ""
    %{tag: "markdown", content: content <> closing}
  end

  # Feishu rich-text literal escaping uses numeric HTML entities so that event
  # text cannot become markup or a mention. Destinations are the intranet Gitea
  # `html_url` values used as-is by decision (RINTO-115); they are not validated.
  defp literal(value) do
    Regex.replace(~r/[[:punct:][:cntrl:]]/u, value, fn char ->
      <<codepoint::utf8>> = char
      "&##{codepoint};"
    end)
  end

  defp actions(links) do
    buttons =
      for {label, key, type} <- [
            {"查看运行", "run", "primary"},
            {"打开仓库", "repository", "default"}
          ],
          url = links[key],
          do: %{tag: "button", type: type, text: plain(label), url: url}

    case buttons do
      [] -> %{tag: "note", elements: [plain("没有可用的 Gitea 跳转链接")]}
      _ -> %{tag: "action", actions: buttons}
    end
  end

  defp columns(background, columns),
    do: %{tag: "column_set", background_style: background, columns: columns}

  defp column(elements),
    do: %{tag: "column", width: "weighted", weight: 1, elements: elements}

  defp text(value), do: %{tag: "div", text: plain(value)}
  defp plain(value), do: %{tag: "plain_text", content: value}

  defp join(values) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end
end
