defmodule RintoPMO.EventBus.Conversation do
  @moduledoc false

  def valid_payload?(
        %{"context" => %{"type" => kind, "id" => id} = context, "agent_id" => agent} = payload
      ) do
    kind in ["issue", "chat"] and map_size(context) == 2 and
      Map.keys(payload) -- ~w(context agent_id summary) == [] and
      identifier?(id) and id not in [".", ".."] and identifier?(agent) and summary?(payload)
  end

  def valid_payload?(_), do: false

  def identifier?(id) when is_binary(id) and byte_size(id) <= 512,
    do: String.trim(id) != "" and not String.contains?(id, <<0>>)

  def identifier?(_), do: false

  defp summary?(%{"summary" => s}), do: is_binary(s) and not String.contains?(s, <<0>>)
  defp summary?(_), do: true
end
