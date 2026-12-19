defmodule RintoPMO.Knowledge.Labels do
  @moduledoc "Read-only label catalogue and direct resource bindings."
  use RintoPMO, :context

  alias RintoPMO.Cases.{Case, CaseLabel}
  alias RintoPMO.Documents.{Document, DocumentLabel}

  alias RintoPMO.Knowledge.{
    Change,
    Fact,
    FactLabel,
    HabitLabel,
    Label,
    Request,
    Skill,
    SkillLabel
  }

  alias RintoPMO.Properties.Property
  alias RintoPMO.Requirements.{Lifecycle, Requirement, RequirementLabel, Tree}

  @type target :: :fact | :habit | :skill | :requirement | :document | :case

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

  @doc "Binds an existing label and reports whether a new binding was inserted."
  @spec bind_with_status(target(), String.t(), selector(), map() | nil) ::
          {:ok, %{label: label(), bound: boolean()}} | {:error, term()}
  def bind_with_status(target, id, {:id, _} = selector, audit \\ nil) do
    {binding, key} = binding_schema(target)

    Repo.transact(fn ->
      with {:ok, row} <- lock_resource(target, id),
           {:ok, label} <- resolve_label(selector),
           {count, _} <- insert_binding(binding, key, id, label.id),
           :ok <- record(count, target, row, "label_bound", label.id, audit) do
        {:ok, %{label: Label.view(label), bound: count == 1}}
      end
    end)
  end

  defp bind_once(target, id, selector, audit) do
    with {:ok, %{label: label}} <- bind_with_status(target, id, selector, audit) do
      {:ok, label}
    end
  end

  defp insert_binding(binding, key, id, label_id) do
    Repo.insert_all(binding, [%{key => id, label_id: label_id}],
      conflict_target: [key, :label_id],
      on_conflict: :nothing
    )
  end

  def unbind(target, id, label_id, audit \\ nil) do
    {binding, key} = binding_schema(target)

    Repo.transact(fn ->
      with {:ok, row} <- lock_resource(target, id),
           {count, _} <- delete_binding(binding, key, id, label_id),
           :ok <- record(count, target, row, "label_unbound", label_id, audit) do
        {:ok, %{unbound: count == 1}}
      end
    end)
  end

  defp delete_binding(binding, key, id, label_id) do
    Repo.delete_all(from b in binding, where: field(b, ^key) == ^id and b.label_id == ^label_id)
  end

  defp resolve_label({:id, id}) do
    # property_id is immutable. Lock the parent first, just like a rename,
    # then recheck the label under SHARE (not the weaker KEY SHARE).
    with property_id when not is_nil(property_id) <-
           Repo.one(from l in Label, where: l.id == ^id, select: l.property_id),
         %Property{} <-
           Repo.one(from p in Property, where: p.id == ^property_id, lock: "FOR SHARE"),
         %Label{} = label <-
           Repo.one(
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
  def binding_schema(:skill), do: {SkillLabel, :skill_id}
  def binding_schema(:requirement), do: {RequirementLabel, :requirement_id}
  def binding_schema(:document), do: {DocumentLabel, :document_id}
  def binding_schema(:case), do: {CaseLabel, :case_id}

  defp resource_query(:document, id) do
    from d in Document,
      where: d.id == ^id and is_nil(d.archived_at) and is_nil(d.requirement_id)
  end

  defp resource_query(:requirement, id), do: from(r in Requirement, where: r.id == ^id)
  defp resource_query(:skill, id), do: from(s in Skill, where: s.id == ^id)
  defp resource_query(:case, id), do: from(c in Case, where: c.id == ^id)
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

  defp lock_resource(target, id), do: lock_row(target, id)

  defp lock_row(target, id) do
    case Repo.one(from r in resource_query(target, id), lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  defp record(0, _target, _row, _action, _label, _audit), do: :ok

  # Case label mutations must bump cases.seq in the same transaction even when
  # audit is nil (e.g. REST label controller). Must precede the audit=nil clause.
  defp record(1, :case, %Case{id: id}, _action, _label_id, _audit) do
    {1, _} = Repo.update_all(from(c in Case, where: c.id == ^id), inc: [seq: 1])
    :ok
  end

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

  defp binding_version(%Skill{current_revision_id: id}) when is_binary(id),
    do: %{"revision_id" => id}

  defp binding_version(%Skill{} = row), do: %{"content_seq" => row.content_seq}

  defp by_name_value(query), do: order_by(query, [l], [l.name, l.position, l.value, l.id])
end
