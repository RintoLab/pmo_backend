defmodule RintoPMOWeb.V1.ConversationFilter do
  @moduledoc """
  Reads a topic list's filters out of request parameters.

  Shared by `RintoPMOWeb.V1.ConversationController` and the MCP topic tools.
  `document_id` is a derived filter over message references, so a topic that
  merely mentioned the document is listed beside one that discussed it.
  """

  @spec parse(map()) :: {:ok, map()} | {:error, :bad_request, map()}
  def parse(params) do
    with {:ok, filter} <- uuid_filter(params, %{}, "actor_id", :actor_id) do
      uuid_filter(params, filter, "document_id", :document_id)
    end
  end

  defp uuid_filter(params, filter, parameter, key) do
    case Map.get(params, parameter) do
      nil ->
        {:ok, filter}

      value ->
        case UUIDv7.cast(value) do
          {:ok, id} -> {:ok, Map.put(filter, key, id)}
          :error -> {:error, :bad_request, %{parameter => ["is invalid"]}}
        end
    end
  end
end
