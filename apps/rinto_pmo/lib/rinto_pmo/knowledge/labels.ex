defmodule RintoPMO.Knowledge.Labels do
  @moduledoc "The shared label catalogue, resource bindings, and label cleanup."
  use RintoPMO, :context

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

  alias RintoPMO.Requirements.{Requirement, RequirementLabel}

  @type target :: :fact | :habit | :skill | :requirement | :document

  @type label :: %{id: String.t(), name: String.t(), value: String.t()}
  @type selector :: {:id, String.t()} | {:pair, String.t(), String.t()}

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

  @doc "Creates a catalogue entry only as a separately granted governance operation."
  def create(name, value) do
    Repo.transact(fn ->
      with {:ok, label} <- resolve_label({:pair, name, value}), do: {:ok, Label.view(label)}
    end)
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

  def bind(target, id, selector, audit), do: bind_once(target, id, selector, audit)

  defp bind_once(target, id, selector, audit) do
    {binding, key} = binding_schema(target)

    Repo.transact(fn ->
      with {:ok, row} <- lock_resource(target, id),
           {:ok, label} <- resolve_label(selector),
           {count, _} <- insert_binding(binding, key, id, label.id),
           :ok <- record(count, target, row, "label_bound", label.id, audit) do
        {:ok, Label.view(label)}
      end
    end)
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

  def cleanup(execute, id \\ nil)

  def cleanup(false, id) do
    labels = Label |> match_field(:id, id) |> unbound() |> by_name_value() |> Repo.all()
    {:ok, cleanup_result(false, labels)}
  end

  def cleanup(true, id) do
    Repo.transact(fn ->
      ids =
        Label
        |> match_field(:id, id)
        |> unbound()
        |> order_by([l], l.id)
        |> select([l], l.id)
        |> lock("FOR UPDATE")
        |> Repo.all()

      # A binder may have committed while the lock query was waiting. Recheck
      # in a fresh statement while holding the locks that both bind paths need.
      {_, deleted} =
        from(l in Label, where: l.id in ^ids, select: l)
        |> unbound()
        |> Repo.delete_all()

      {:ok, cleanup_result(true, Enum.sort_by(deleted, &{&1.name, &1.value}))}
    end)
  end

  defp cleanup_result(execute, labels),
    do: %{execute: execute, labels: Enum.map(labels, &Label.view/1)}

  defp resolve_label({:id, id}) do
    case Repo.one(from l in Label, where: l.id == ^id, lock: "FOR KEY SHARE") do
      nil -> {:error, :not_found}
      label -> {:ok, label}
    end
  end

  defp resolve_label({:pair, name, value}) do
    # Return the existing row on conflict and lock it until the binding commits.
    # A DO NOTHING followed by SELECT would leave a gap for cleanup to delete it.
    Repo.insert(%Label{name: String.trim(name), value: String.trim(value)},
      on_conflict: {:replace, [:name]},
      conflict_target: [:name, :value],
      returning: true
    )
  end

  @doc false
  def binding_schema(:fact), do: {FactLabel, :fact_id}
  def binding_schema(:habit), do: {HabitLabel, :habit_id}
  def binding_schema(:skill), do: {SkillLabel, :skill_id}
  def binding_schema(:requirement), do: {RequirementLabel, :requirement_id}
  def binding_schema(:document), do: {DocumentLabel, :document_id}

  defp resource_query(:document, id) do
    from d in Document,
      where: d.id == ^id and is_nil(d.archived_at) and is_nil(d.requirement_id)
  end

  defp resource_query(:requirement, id), do: from(r in Requirement, where: r.id == ^id)
  defp resource_query(:skill, id), do: from(s in Skill, where: s.id == ^id)
  defp resource_query(type, id), do: from(r in Fact.of_type(type), where: r.id == ^id)

  defp lock_resource(target, id) do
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

  defp binding_version(%Skill{current_revision_id: id}) when is_binary(id),
    do: %{"revision_id" => id}

  defp binding_version(%Skill{} = row), do: %{"content_seq" => row.content_seq}

  defp unbound(query) do
    from l in query,
      as: :label,
      where:
        not exists(from b in HabitLabel, where: b.label_id == parent_as(:label).id) and
          not exists(from b in SkillLabel, where: b.label_id == parent_as(:label).id) and
          not exists(from b in FactLabel, where: b.label_id == parent_as(:label).id) and
          not exists(from b in RequirementLabel, where: b.label_id == parent_as(:label).id) and
          not exists(from b in DocumentLabel, where: b.label_id == parent_as(:label).id)
  end

  defp by_name_value(query), do: order_by(query, [l], [l.name, l.value, l.id])
end
