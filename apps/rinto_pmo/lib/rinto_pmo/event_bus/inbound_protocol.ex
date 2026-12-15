defmodule RintoPMO.EventBus.InboundProtocol do
  @moduledoc false

  @fields ~w(source type event_id payload)
  @declared ~w(agent.notification conversation.stage_completed)

  def identify(headers, body) when is_map(body) and not is_struct(body) do
    events =
      for {"x-gitea-event", raw} <- headers,
          value <- String.split(raw, ","),
          do: String.trim(value)

    classify(events, headers, body)
  end

  def identify(_, _), do: {:error, :invalid_fields}

  defp classify([], headers, body), do: declaration(headers, body)

  defp classify(events, _, body) do
    cond do
      declared?(body) -> conflict()
      "" in events -> missing()
      length(Enum.uniq(events)) > 1 -> conflict()
      events == ["workflow_run"] -> :gitea
      true -> :ignored
    end
  end

  defp declared?(body) do
    body["source"] == "multica" or body["type"] in @declared or
      Enum.all?(@fields, &Map.has_key?(body, &1))
  end

  defp declaration(headers, %{"source" => "multica"}) do
    if Enum.any?(headers, fn {key, _} ->
         key in ["x-gitea-delivery", "x-gitea-event-type", "x-gitea-signature"]
       end),
       do: conflict(),
       else: :multica
  end

  defp declaration(_, %{"source" => _}), do: {:error, :invalid_fields}
  defp declaration(_, _), do: missing()

  defp conflict, do: {:error, {:invalid_fields, %{protocol: "conflict"}}}
  defp missing, do: {:error, {:invalid_fields, %{protocol: "missing"}}}
end
