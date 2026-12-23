defmodule RintoPMO.Cases.Writes do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Cases.{Access, Content, FactLink, Input, KnowledgeTargets, LabelLink}
  alias RintoPMO.Knowledge.{Label, Request}

  @mark_operation "case_document_mark"

  def set_knowledge(access, id, type, target, desired) when type in [:fact, :habit] do
    direction = if desired, do: "link", else: "unlink"

    with :ok <- allowed(Access.allows?(access, "tool:case-#{direction}_#{type}")),
         :ok <- allowed(Access.detail?(access, :case) and Access.detail?(access, type)),
         {:ok, id} <- Input.id(id, :id),
         {:ok, target} <- Input.id(target, :target_id) do
      Repo.transact(fn -> knowledge_change(access, id, type, target, desired) end)
    end
  end

  defp knowledge_change(access, id, type, target, desired) do
    with {:ok, record} <- Content.lock_case(id),
         {:ok, fact} <- KnowledgeTargets.lock(target, type),
         :ok <- KnowledgeTargets.allow_change(access, fact, desired) do
      set_edge(record, FactLink, :fact_id, target, desired)
    end
  end

  def set_label(access, id, target, desired) do
    key = if desired, do: "tool:case-bind_label", else: "tool:case-unbind_label"

    with :ok <- allowed(Access.allows?(access, key)),
         {:ok, id} <- Input.id(id, :id),
         {:ok, target} <- Input.id(target, :label_id) do
      Repo.transact(fn -> label_change(id, target, desired) end)
    end
  end

  defp label_change(id, target, desired) do
    with {:ok, record} <- Content.lock_case(id), :ok <- lock_label(target, desired) do
      set_edge(record, LabelLink, :label_id, target, desired)
    end
  end

  def mark(access, id, desired, request_id) do
    key = if desired, do: "tool:case-void", else: "tool:case-unvoid"

    with :ok <- allowed(Access.allows?(access, key)),
         {:ok, id} <- Input.id(id, :id),
         {:ok, request_id} <- Input.id(request_id, :request_id) do
      Repo.transact(fn -> mark_change(id, desired, request_id) end)
    end
  end

  defp mark_change(id, desired, request_id) do
    with {:ok, record} <- Content.lock_case(id),
         {:ok, {outcome, result}} <-
           Request.run_with_status(@mark_operation, id, request_id, %{desired: desired}, fn ->
             set_mark(record, desired)
           end) do
      {:ok, Map.put(result, "replayed", outcome == :replayed)}
    end
  end

  def delete_mark_receipts(id) do
    Repo.delete_all(
      from r in "knowledge_requests", where: r.operation == ^@mark_operation and r.scope == ^id
    )
  end

  defp set_mark(record, desired) do
    changed = record.pending_delete != desired

    if changed, do: Content.touch!(record, pending_delete: desired)
    {:ok, %{"id" => record.id, "changed" => changed}}
  end

  defp lock_label(_id, false), do: :ok

  defp lock_label(id, true) do
    case Repo.one(from l in Label, where: l.id == ^id, select: l.id, lock: "FOR KEY SHARE") do
      nil -> {:error, :not_found}
      _ -> :ok
    end
  end

  defp set_edge(record, schema, field, target, desired) do
    {changed, _} = write_edge(record.id, schema, field, target, desired)
    if changed == 1, do: Content.touch!(record)
    {:ok, %{id: record.id, changed: changed == 1}}
  end

  defp write_edge(id, schema, field, target, true) do
    Repo.insert_all(schema, [%{:case_id => id, field => target}], on_conflict: :nothing)
  end

  defp write_edge(id, schema, field, target, false) do
    Repo.delete_all(from x in schema, where: x.case_id == ^id and field(x, ^field) == ^target)
  end

  defp allowed(true), do: :ok
  defp allowed(false), do: {:error, :forbidden}
end
