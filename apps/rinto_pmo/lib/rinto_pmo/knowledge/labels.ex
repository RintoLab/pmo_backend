defmodule RintoPMO.Knowledge.Labels do
  @moduledoc "The shared label catalogue, habit and skill binding operations, and label cleanup."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{FactLabel, Habit, HabitLabel, Label, Skill, SkillLabel}

  @type target :: :habit | :skill

  @type label :: %{id: String.t(), name: String.t(), value: String.t()}
  @type selector :: {:id, String.t()} | {:pair, String.t(), String.t()}

  @spec list() :: [label()]
  def list do
    Label |> by_name_value() |> Repo.all() |> Enum.map(&Label.view/1)
  end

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

  @spec bind(target(), String.t(), selector()) ::
          {:ok, label()} | {:error, :not_found | Ecto.Changeset.t()}
  def bind(target, id, selector) do
    {resource, binding, key} = schemas(target)

    Repo.transact(fn ->
      with :ok <- lock_resource(resource, id),
           {:ok, label} <- resolve_label(selector) do
        Repo.insert_all(binding, [%{key => id, label_id: label.id}],
          conflict_target: [key, :label_id],
          on_conflict: :nothing
        )

        {:ok, Label.view(label)}
      end
    end)
  end

  @spec unbind(target(), String.t(), String.t()) ::
          {:ok, %{unbound: boolean()}} | {:error, :not_found}
  def unbind(target, id, label_id) do
    {resource, binding, key} = schemas(target)

    Repo.transact(fn ->
      with :ok <- lock_resource(resource, id) do
        {count, _} =
          Repo.delete_all(
            from b in binding, where: field(b, ^key) == ^id and b.label_id == ^label_id
          )

        {:ok, %{unbound: count == 1}}
      end
    end)
  end

  @spec cleanup(boolean()) :: {:ok, %{execute: boolean(), labels: [label()]}}
  def cleanup(false) do
    labels = Label |> unbound() |> by_name_value() |> Repo.all()
    {:ok, cleanup_result(false, labels)}
  end

  def cleanup(true) do
    Repo.transact(fn ->
      ids =
        Label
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

  defp schemas(:habit), do: {Habit, HabitLabel, :habit_id}
  defp schemas(:skill), do: {Skill, SkillLabel, :skill_id}

  defp resource_query(resource, id), do: from(r in resource, where: r.id == ^id)

  defp lock_resource(resource, id) do
    case Repo.one(from r in resource_query(resource, id), select: r.id, lock: "FOR KEY SHARE") do
      nil -> {:error, :not_found}
      _ -> :ok
    end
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
