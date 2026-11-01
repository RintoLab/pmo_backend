defmodule RintoPMOWeb.V1.ProposalFilter do
  @moduledoc """
  Reads a proposal list's filters out of request parameters.

  Shared by `RintoPMOWeb.V1.BlockProposalController` and the MCP document
  tools. `conversation_id` is the caller's topic; the controller passes it as a
  query parameter, and the MCP tool adds it after resolving the topic it is
  running in.
  """

  alias RintoPMO.Documents.BlockProposal

  @statuses Map.new(BlockProposal.statuses(), &{Atom.to_string(&1), &1})

  @spec parse(map()) :: {:ok, map()} | {:error, :bad_request, map()}
  def parse(params) do
    with {:ok, filter} <- status_filter(params, %{}),
         {:ok, filter} <- id_filter(params, filter, "block_id", :block_id) do
      id_filter(params, filter, "conversation_id", :conversation_id)
    end
  end

  defp status_filter(params, filter) do
    case Map.get(params, "status") do
      nil ->
        {:ok, filter}

      value ->
        case Map.fetch(@statuses, value) do
          {:ok, status} -> {:ok, Map.put(filter, :status, status)}
          :error -> {:error, :bad_request, %{"status" => ["is invalid"]}}
        end
    end
  end

  defp id_filter(params, filter, key, field) do
    case Map.get(params, key) do
      nil ->
        {:ok, filter}

      value ->
        case UUIDv7.cast(value) do
          {:ok, id} -> {:ok, Map.put(filter, field, id)}
          :error -> {:error, :bad_request, %{key => ["is invalid"]}}
        end
    end
  end
end
