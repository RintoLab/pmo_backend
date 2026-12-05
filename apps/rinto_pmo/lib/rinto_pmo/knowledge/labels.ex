defmodule RintoPMO.Knowledge.Labels do
  @moduledoc "The shared label catalogue, habit and skill binding operations, and label cleanup."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{
    Change,
    Fact,
    FactLabel,
    Habit,
    HabitLabel,
    Label,
    Request,
    Skill,
    SkillLabel
  }

  @type target :: :fact | :habit | :skill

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

  defp match_field(query, _key, nil), do: query
  defp match_field(query, key, value), do: where(query, [l], field(l, ^key) == ^value)

  @spec list_for(target(), String.t()) :: {:ok, [label()]} | {:error, :not_found}
  def list_for(target, id) do
    {resource, binding, key} = schemas(target)

    if Repo.exists?(resource_query(resource, id)) do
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
    {resource, binding, key} = schemas(target)

    Repo.transact(fn ->
      with {:ok, row} <- lock_resource(resource, id),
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
    {resource, binding, key} = schemas(target)

    Repo.transact(fn ->
      with {:ok, row} <- lock_resource(resource, id),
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

  defp schemas(:fact), do: {Fact, FactLabel, :fact_id}
  defp schemas(:habit), do: {Habit, HabitLabel, :habit_id}
  defp schemas(:skill), do: {Skill, SkillLabel, :skill_id}

  defp resource_query(resource, id), do: from(r in resource, where: r.id == ^id)

  defp lock_resource(resource, id) do
    case Repo.one(from r in resource_query(resource, id), lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  defp record(0, _target, _row, _action, _label, _audit), do: :ok
  defp record(_count, _target, _row, _action, _label, nil), do: :ok

  defp record(1, target, row, action, label_id, audit) do
    version =
      case row do
        %Fact{} ->
          %{
            "fact_id" => row.id,
            "current_revision_id" => row.current_revision_id,
            "pending_revision_id" => row.pending_revision_id,
            "revision_id" => row.current_revision_id
          }

        _ ->
          %{"content_seq" => row.content_seq}
      end

    Change.record(target, row.id, action, Map.put(version, "label_id", label_id), audit)
  end

  defp unbound(query) do
    from l in query,
      as: :label,
      where:
        not exists(from b in HabitLabel, where: b.label_id == parent_as(:label).id) and
          not exists(from b in SkillLabel, where: b.label_id == parent_as(:label).id) and
          not exists(from b in FactLabel, where: b.label_id == parent_as(:label).id)
  end

  defp by_name_value(query), do: order_by(query, [l], [l.name, l.value])
end
