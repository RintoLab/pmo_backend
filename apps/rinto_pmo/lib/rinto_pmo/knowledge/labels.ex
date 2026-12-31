defmodule RintoPMO.Knowledge.Labels do
  @moduledoc "Read-only label catalogue and direct resource bindings."
  use RintoPMO, :context

  alias RintoPMO.Documents.{Document, DocumentLabel, OwnerPolicy}

  alias RintoPMO.Knowledge.{
    Change,
    Fact,
    FactLabel,
    HabitLabel,
    Label,
    Request
  }

  alias RintoPMO.Properties.Property
  alias RintoPMO.Requirements.{Lifecycle, Requirement, RequirementLabel, Tree}
  alias RintoPMO.Reviews.Authority

  @type target :: :fact | :habit | :requirement | :document

  @type label :: %{
          id: String.t(),
          property_id: String.t(),
          name: String.t(),
          value: String.t(),
          position: non_neg_integer()
        }
  @type selector :: {:id, String.t()}

  def list(k \\ nil, v \\ nil) do
    Label
    |> match_field(:name, k)
    |> match_field(:value, v)
    |> by_name_value()
    |> Repo.all()
    |> Enum.map(&Label.view/1)
  end

  @doc false
  def filter_records(query, target, %{label_ids: [_ | _] = ids, label_match: mode}) do
    where(query, [record], record.id in subquery(matching_record_ids(target, mode, ids)))
  end

  def filter_records(query, target, %{label_id: id}) when not is_nil(id) do
    where(query, [record], record.id in subquery(matching_record_ids(target, "any", [id])))
  end

  def filter_records(query, _target, _filters), do: query

  @doc false
  def matching_record_ids(target, mode, ids) do
    {binding, key} = binding_schema(target)
    matches = from b in binding, where: b.label_id in ^ids, select: field(b, ^key)

    case mode do
      "any" ->
        matches

      "all" ->
        matches
        |> group_by([b], field(b, ^key))
        |> having([b], count(b.label_id) == ^length(ids))
    end
  end

  defp match_field(query, _key, nil), do: query
  defp match_field(query, key, value), do: where(query, [l], field(l, ^key) == ^value)

  @spec read_document(term(), String.t()) ::
          {:ok, %{document_id: String.t(), labels: [label()], writable: boolean()}}
          | {:error, atom()}
  def read_document(caller, document_id) do
    OwnerPolicy.read_document_labels(caller, document_id, &list_document_labels(Repo, &1))
  end

  @spec bind_document(term(), String.t(), String.t(), keyword()) ::
          {:ok, label() | %{result: String.t()}} | {:error, term()}
  def bind_document(caller, document_id, label_id, opts \\ []) do
    OwnerPolicy.transact_document_label_write(
      caller,
      document_id,
      :bind,
      fn repo, owner -> bind_document_locked(repo, owner.document.id, label_id) end,
      opts
    )
  end

  @spec unbind_document(term(), String.t(), String.t(), keyword()) ::
          {:ok, %{unbound: boolean()} | %{result: String.t()}} | {:error, term()}
  def unbind_document(caller, document_id, label_id, opts \\ []) do
    OwnerPolicy.transact_document_label_write(
      caller,
      document_id,
      :unbind,
      fn repo, owner -> unbind_document_locked(repo, owner.document.id, label_id) end,
      opts
    )
  end

  @doc false
  @spec list_document_labels(module(), String.t()) :: [label()]
  def list_document_labels(repo, document_id) do
    from(l in Label,
      join: b in DocumentLabel,
      on: b.label_id == l.id,
      where: b.document_id == ^document_id
    )
    |> by_name_value()
    |> repo.all()
    |> Enum.map(&Label.view/1)
  end

  @doc false
  @spec list_document_labels_batch(module(), [String.t()]) :: %{optional(String.t()) => [label()]}
  def list_document_labels_batch(_repo, []), do: %{}

  def list_document_labels_batch(repo, document_ids) when is_list(document_ids) do
    from(l in Label,
      join: b in DocumentLabel,
      on: b.label_id == l.id,
      where: b.document_id in ^document_ids,
      order_by: [l.name, l.position, l.value, l.id],
      select: {b.document_id, l}
    )
    |> repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, label} -> Label.view(label) end)
  end

  @doc false
  def bind_document_locked(repo, document_id, label_id) do
    with {:ok, label} <- resolve_label(repo, {:id, label_id}) do
      {count, _} =
        repo.insert_all(DocumentLabel, [%{document_id: document_id, label_id: label.id}],
          conflict_target: [:document_id, :label_id],
          on_conflict: :nothing
        )

      outcome = if count == 1, do: :changed, else: :unchanged
      {:ok, {outcome, Label.view(label)}}
    end
  end

  @doc false
  def unbind_document_locked(repo, document_id, label_id) do
    {count, _} =
      repo.delete_all(
        from b in DocumentLabel,
          where: b.document_id == ^document_id and b.label_id == ^label_id
      )

    outcome = if count == 1, do: :changed, else: :unchanged
    {:ok, {outcome, %{unbound: count == 1}}}
  end

  @spec list_for(target(), String.t()) :: {:ok, [label()]} | {:error, :not_found}
  def list_for(target, id) do
    {binding, key} = binding_schema(target)

    if Repo.exists?(resource_query(target, id)) do
      labels =
        from(l in Label,
          join: b in ^binding,
          on: b.label_id == l.id,
          where: field(b, ^key) == ^id
        )
        |> by_name_value()
        |> Repo.all()
        |> Enum.map(&Label.view/1)

      {:ok, labels}
    else
      {:error, :not_found}
    end
  end

  def bind(target, id, selector, audit \\ nil)

  def bind(target, id, {:id, label_id}, %{request_id: request_id} = audit)
      when is_binary(request_id) do
    Request.run("#{target}_label_bind", id, request_id, %{label_id: label_id}, fn ->
      with {:ok, label} <- bind_once(target, id, {:id, label_id}, audit) do
        {:ok, %{"id" => label.id, "name" => label.name, "value" => label.value}}
      end
    end)
  end

  def bind(target, id, {:id, _} = selector, audit), do: bind_once(target, id, selector, audit)

  # The MCP path must enter through the Actor and original credential locks;
  # trusted internal callers use the same mutation without a second lock order.
  def write_knowledge(caller, type, operation, id, label_id)
      when type in [:fact, :habit] and operation in [:bind_label, :unbind_label] do
    Authority.write(caller, "tool:#{type}-#{operation}", fn _repo, auth ->
      audit = %{actor_id: auth.actor_id, channel: "mcp"}

      type |> apply_change(operation, id, label_id, audit) |> authorized_receipt()
    end)
  end

  defp authorized_receipt({:ok, {count, receipt}}) do
    outcome = if count == 1, do: :changed, else: :unchanged
    {:ok, {outcome, receipt, fn _auth -> true end}}
  end

  defp authorized_receipt(error), do: error

  defp bind_once(target, id, {:id, label_id}, audit) do
    run_change(target, :bind_label, id, label_id, audit)
  end

  defp run_change(target, operation, id, label_id, audit) do
    Repo.transact(fn ->
      with {:ok, {_count, receipt}} <- apply_change(target, operation, id, label_id, audit),
           do: {:ok, receipt}
    end)
  end

  defp apply_change(target, :bind_label, id, label_id, audit) do
    {binding, key} = binding_schema(target)

    with {:ok, row} <- lock_resource(target, id),
         {:ok, label} <- resolve_label({:id, label_id}),
         {count, _} <- insert_binding(binding, key, id, label.id),
         :ok <- record(count, target, row, "label_bound", label.id, audit) do
      {:ok, {count, Label.view(label)}}
    end
  end

  defp apply_change(target, :unbind_label, id, label_id, audit) do
    {binding, key} = binding_schema(target)

    with {:ok, row} <- lock_resource(target, id),
         {count, _} <- delete_binding(binding, key, id, label_id),
         :ok <- record(count, target, row, "label_unbound", label_id, audit) do
      {:ok, {count, %{unbound: count == 1}}}
    end
  end

  defp insert_binding(binding, key, id, label_id) do
    Repo.insert_all(binding, [%{key => id, label_id: label_id}],
      conflict_target: [key, :label_id],
      on_conflict: :nothing
    )
  end

  def unbind(target, id, label_id, audit \\ nil),
    do: run_change(target, :unbind_label, id, label_id, audit)

  defp delete_binding(binding, key, id, label_id) do
    Repo.delete_all(from b in binding, where: field(b, ^key) == ^id and b.label_id == ^label_id)
  end

  defp resolve_label(selector), do: resolve_label(Repo, selector)

  defp resolve_label(repo, {:id, id}) do
    # property_id is immutable. Lock the parent first, just like a rename,
    # then recheck the label under SHARE (not the weaker KEY SHARE).
    with property_id when not is_nil(property_id) <-
           repo.one(from l in Label, where: l.id == ^id, select: l.property_id),
         %Property{} <-
           repo.one(from p in Property, where: p.id == ^property_id, lock: "FOR SHARE"),
         %Label{} = label <-
           repo.one(
             from l in Label,
               where: l.id == ^id and l.property_id == ^property_id,
               lock: "FOR SHARE"
           ) do
      {:ok, label}
    else
      nil -> {:error, :not_found}
    end
  end

  @doc false
  def binding_schema(:fact), do: {FactLabel, :fact_id}
  def binding_schema(:habit), do: {HabitLabel, :habit_id}
  def binding_schema(:requirement), do: {RequirementLabel, :requirement_id}
  def binding_schema(:document), do: {DocumentLabel, :document_id}

  defp resource_query(:document, id), do: from(d in Document, where: d.id == ^id)

  defp resource_query(:requirement, id), do: from(r in Requirement, where: r.id == ^id)
  defp resource_query(type, id), do: from(r in Fact.of_type(type), where: r.id == ^id)

  defp lock_resource(:requirement, id) do
    Lifecycle.lock_tree_for_read()

    with {:ok, row} <- lock_row(:requirement, id) do
      if Tree.open?(row) do
        {:ok, row}
      else
        {:error,
         Ecto.Changeset.add_error(
           Ecto.Changeset.change(row),
           :status,
           "only open, unarchived requirements can be edited"
         )}
      end
    end
  end

  defp lock_resource(:document, id) do
    case Repo.one(
           from d in Document, where: d.id == ^id and is_nil(d.archived_at), lock: "FOR UPDATE"
         ) do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  defp lock_resource(target, id), do: lock_row(target, id)

  defp lock_row(target, id) do
    case Repo.one(from r in resource_query(target, id), lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  defp record(0, _target, _row, _action, _label, _audit), do: :ok
  defp record(_count, _target, _row, _action, _label, nil), do: :ok

  defp record(1, target, row, action, label_id, audit) do
    version = binding_version(row)
    Change.record(target, row.id, action, Map.put(version, "label_id", label_id), audit)
  end

  defp binding_version(%Fact{} = row) do
    %{
      "#{row.type}_id" => row.id,
      "current_revision_id" => row.current_revision_id,
      "pending_revision_id" => row.pending_revision_id,
      "revision_id" => row.current_revision_id
    }
  end

  defp by_name_value(query), do: order_by(query, [l], [l.name, l.position, l.value, l.id])
end
