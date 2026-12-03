defmodule RintoPMO.EventBus.GiteaContext do
  @moduledoc false
  alias RintoPMO.EventBus.GiteaLinks

  def normalize(body, payload, base) do
    run = body["workflow_run"]
    sha = sha(run["head_sha"])
    {prs, root_pr} = pull_requests(body["pull_request"], run["pull_requests"])

    links =
      GiteaLinks.normalize(base, payload, sha, %{
        repository: body["repository"]["html_url"],
        run: run["html_url"],
        pr: root_pr
      })

    %{
      "display_title" => text(run["display_title"]),
      "head_sha" => sha,
      "head_branch" => text(run["head_branch"]),
      "prs" => prs,
      "event" => text(run["event"]),
      "sender_login" => sender_login(body["sender"]),
      "run_number" => positive(run["run_number"]),
      "started_at" => instant(run["started_at"]),
      "completed_at" => if(payload["status"] != "in_progress", do: instant(run["completed_at"])),
      "links" => links
    }
    |> Map.reject(fn {_, value} -> value in [nil, [], %{}] end)
  end

  defp sender_login(%{"login" => value}), do: text(value)
  defp sender_login(_), do: nil

  defp text(value) when is_binary(value) do
    if String.valid?(value) do
      trimmed = String.trim(value)

      if byte_size(trimmed) in 1..1024 and not Regex.match?(~r/\p{Cc}/u, trimmed),
        do: trimmed
    end
  end

  defp text(_), do: nil

  defp sha(value) when is_binary(value) and byte_size(value) in [40, 64] do
    if Regex.match?(~r/\A[0-9a-f]+\z/i, value) and String.trim(value, "0") != "",
      do: String.downcase(value, :ascii)
  end

  defp sha(_), do: nil

  defp pull_requests(%{"number" => number} = root, _) when is_integer(number) and number > 0,
    do: {[number], {number, root["html_url"]}}

  defp pull_requests(_, list) when is_list(list) do
    numbers =
      for %{"number" => number} <- list, is_integer(number) and number > 0, uniq: true, do: number

    {Enum.sort(numbers), nil}
  end

  defp pull_requests(_, _), do: {[], nil}

  defp positive(value) when is_integer(value) and value > 0, do: value
  defp positive(_), do: nil

  defp instant(value) when is_binary(value) do
    with true <-
           Regex.match?(
             ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})\z/,
             value
           ),
         {:ok, time, _offset} <- DateTime.from_iso8601(value),
         {micros, _precision} = time.microsecond,
         true <-
           {time.year, time.month, time.day, time.hour, time.minute, time.second, micros} not in [
             {1, 1, 1, 0, 0, 0, 0},
             {1970, 1, 1, 0, 0, 0, 0}
           ] do
      DateTime.to_iso8601(%{time | microsecond: {micros, 6}})
    else
      _invalid -> nil
    end
  end

  defp instant(_), do: nil
end
