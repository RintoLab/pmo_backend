defmodule RintoPMO.Documents.ChangeCache do
  @moduledoc """
  Local cache for provisional change IDs. No document state or publication
  decisions are kept here. A restart or eviction invalidates unpinned IDs.
  """
  use Agent

  alias RintoPMO.Documents.ChangeSnapshot

  @max_documents 64
  @extra_per_document 256

  def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  def assign(document_id, base_id, changes) do
    Agent.get_and_update(__MODULE__, fn cache ->
      {_tick, previous, history} = Map.get(cache, document_id, {0, %{}, []})

      active = Enum.map(changes, &reuse_or_create(previous, document_id, base_id, &1))

      active_by_change = Map.new(active, &{{&1.base_revision_id, &1.actor_id, &1.change}, &1})
      retired = Map.drop(previous, Map.keys(active_by_change)) |> Map.values()
      history = Enum.take(retired ++ history, @extra_per_document)

      cache =
        cache
        |> Map.put(document_id, {System.unique_integer([:monotonic]), active_by_change, history})
        |> evict()

      {active, cache}
    end)
  end

  def fetch(document_id, id) do
    Agent.get(__MODULE__, fn cache -> find_change(Map.get(cache, document_id), id) end)
  end

  defp find_change({_tick, active, history}, id) do
    Enum.find(Map.values(active), &(&1.id == id)) || Enum.find(history, &(&1.id == id))
  end

  defp find_change(nil, _id), do: nil

  defp reuse_or_create(previous, document_id, base_id, {actor_id, change}) do
    Map.get_lazy(previous, {base_id, actor_id, change}, fn ->
      %ChangeSnapshot{
        id: UUIDv7.generate(),
        document_id: document_id,
        base_revision_id: base_id,
        actor_id: actor_id,
        change: change,
        computed_at: DateTime.utc_now()
      }
    end)
  end

  defp evict(cache) when map_size(cache) <= @max_documents, do: cache

  defp evict(cache) do
    {oldest, _} = Enum.min_by(cache, fn {_id, {tick, _, _}} -> tick end)
    Map.delete(cache, oldest)
  end
end
