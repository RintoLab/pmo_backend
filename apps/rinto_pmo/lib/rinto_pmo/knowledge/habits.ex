defmodule RintoPMO.Knowledge.Habits do
  @moduledoc "Habit lifecycle and the provenance of published skills."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{Habit, HabitLabel, Request, Skill, SkillLabel}

  def register(attrs, audit) do
    {request_id, input} = Map.pop!(attrs, :request_id)

    Request.run("habit_register", "", request_id, input, fn ->
      habit =
        %Habit{
          body: input.body,
          reference: input.reference,
          registered_at: DateTime.utc_now(),
          registered_via: Map.put(audit, :source, input.source)
        }
        |> Repo.insert!()

      {:ok, %{"habit_id" => habit.id, "confirmed" => false, "archived" => false}}
    end)
  end

  def list(%{confirmed: confirmed, archived: archived} = filters) do
    from(h in Habit, order_by: h.id)
    |> by_state(:confirmed_at, confirmed)
    |> by_state(:archived_at, archived)
    |> by_label(Map.get(filters, :label_id))
    |> Repo.all()
    |> Enum.map(&habit_view/1)
  end

  def show(id) do
    case Repo.get(Habit, id) do
      nil -> {:error, :not_found}
      habit -> {:ok, habit |> Repo.preload(:skills) |> habit_view()}
    end
  end

  def temporary_skill do
    bodies =
      Repo.all(
        from h in Habit,
          where: not is_nil(h.confirmed_at) and is_nil(h.archived_at),
          order_by: [asc: h.confirmed_at, asc: h.id],
          select: h.body
      )

    markdown = Enum.join(bodies, "\n\n")
    %{markdown: markdown, count: length(bodies), byte_length: byte_size(markdown)}
  end

  def confirm(id) do
    Repo.transact(fn ->
      with {:ok, [habit]} <- lock_habits([id]) do
        habit = set_once(habit, :confirmed_at, confirmed_at: DateTime.utc_now())

        {:ok, habit_view(habit)}
      end
    end)
  end

  def archive(%{ids: ids, skill_id: skill_id}, audit) do
    Repo.transact(fn ->
      with {:ok, habits} <- lock_habits(ids),
           :ok <- verify_sources(ids, skill_id) do
        attrs = [
          archived_at: DateTime.utc_now(),
          archived_by: audit.actor_id,
          archived_via: audit
        ]

        {:ok,
         Enum.map(habits, fn habit ->
           habit |> set_once(:archived_at, attrs) |> habit_view()
         end)}
      end
    end)
  end

  def record_skill(%{name: name, artifact_ref: reference, habit_ids: ids}, audit) do
    Repo.transact(fn ->
      with {:ok, _habits} <- lock_habits(ids) do
        now = DateTime.utc_now()

        artifact_ref = String.trim(reference)

        Repo.insert!(
          %Skill{
            name: name,
            artifact_ref: artifact_ref,
            recorded_at: now,
            recorded_via: audit
          },
          on_conflict: :nothing,
          conflict_target: :artifact_ref
        )

        skill = Repo.get_by!(Skill, artifact_ref: artifact_ref)

        record_sources(skill.id, ids, now, audit)
        {:ok, %{skill_id: skill.id}}
      end
    end)
  end

  @spec list_skills(String.t() | nil) :: [map()]
  def list_skills(label_id \\ nil) do
    from(s in Skill, order_by: s.id)
    |> by_skill_label(label_id)
    |> Repo.all()
    |> Enum.map(&skill_view/1)
  end

  def show_skill(id) do
    case Repo.get(Skill, id) do
      nil -> {:error, :not_found}
      skill -> {:ok, skill |> Repo.preload(:habits) |> skill_view()}
    end
  end

  defp record_sources(id, habit_ids, now, audit) do
    # The join has no Ecto schema. Dump UUIDs before using the raw table.
    skill_id = Ecto.UUID.dump!(id)

    sources =
      Enum.map(habit_ids, fn habit_id ->
        %{
          skill_id: skill_id,
          habit_id: Ecto.UUID.dump!(habit_id),
          recorded_at: now,
          recorded_via: audit
        }
      end)

    Repo.insert_all("skill_sources", sources, on_conflict: :nothing)
  end

  defp lock_habits(ids) do
    habits = Repo.all(from h in Habit, where: h.id in ^ids, order_by: h.id, lock: "FOR UPDATE")
    if length(habits) == length(ids), do: {:ok, habits}, else: {:error, :not_found}
  end

  defp verify_sources(_ids, nil), do: :ok

  defp verify_sources(ids, skill_id) do
    case Repo.get(Skill, skill_id) do
      nil ->
        {:error, :not_found}

      skill ->
        count = Repo.aggregate(where(Ecto.assoc(skill, :habits), [h], h.id in ^ids), :count)
        if count == length(ids), do: :ok, else: {:error, :skill_source_conflict}
    end
  end

  defp set_once(record, key, attrs) do
    if is_nil(Map.fetch!(record, key)) do
      record |> Ecto.Changeset.change(attrs) |> Repo.update!()
    else
      record
    end
  end

  defp by_state(query, _field, nil), do: query
  defp by_state(query, field, true), do: where(query, [h], not is_nil(field(h, ^field)))
  defp by_state(query, field, false), do: where(query, [h], is_nil(field(h, ^field)))

  defp by_label(query, nil), do: query

  defp by_label(query, label_id) do
    habits = from b in HabitLabel, where: b.label_id == ^label_id, select: b.habit_id
    where(query, [h], h.id in subquery(habits))
  end

  defp by_skill_label(query, nil), do: query

  defp by_skill_label(query, label_id) do
    skills = from b in SkillLabel, where: b.label_id == ^label_id, select: b.skill_id
    where(query, [s], s.id in subquery(skills))
  end

  defp habit_view(habit) do
    view =
      Map.take(habit, [
        :id,
        :body,
        :reference,
        :registered_at,
        :registered_via,
        :confirmed_at,
        :confirmed_by,
        :archived_at,
        :archived_by,
        :archived_via
      ])
      |> Map.merge(%{
        confirmed: not is_nil(habit.confirmed_at),
        archived: not is_nil(habit.archived_at)
      })

    if Ecto.assoc_loaded?(habit.skills) do
      Map.put(view, :skills, habit.skills |> Enum.sort_by(& &1.id) |> Enum.map(&skill_view/1))
    else
      view
    end
  end

  defp skill_view(skill) do
    view = Map.take(skill, [:id, :name, :artifact_ref, :recorded_at, :recorded_via])

    if Ecto.assoc_loaded?(skill.habits) do
      Map.put(view, :habits, skill.habits |> Enum.sort_by(& &1.id) |> Enum.map(&habit_view/1))
    else
      view
    end
  end
end
