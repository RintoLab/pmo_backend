defmodule RintoPMO.Knowledge.Habits do
  @moduledoc "Habit lifecycle and the provenance of published skills."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{
    Change,
    Habit,
    HabitLabel,
    Request,
    SemanticRead,
    Skill,
    SkillLabel,
    Skills
  }

  def register(attrs, audit) do
    {request_id, input} = Map.pop!(attrs, :request_id)

    Request.run("habit_register", "", request_id, input, fn ->
      with {:ok, actor_id} <- registration_actor(audit) do
        habit =
          %Habit{
            actor_id: actor_id,
            body: input.body,
            reference: input.reference,
            registered_at: DateTime.utc_now(),
            registered_via: Map.put(audit, :source, input.source)
          }
          |> Repo.insert!()

        with :ok <-
               Change.record(:habit, habit.id, "created", version(habit), audit, approval(habit)) do
          {:ok,
           %{
             "habit_id" => habit.id,
             "confirmed" => false,
             "archived" => false,
             "content_seq" => 1
           }}
        end
      end
    end)
  end

  # Temporary adapter while clients cut over, never a source of an agent binding.
  defp registration_actor(%{channel: "http_api"}), do: {:ok, nil}
  defp registration_actor(audit), do: Change.creator(audit)

  def update(%{id: id, expected_content_seq: seq, body: body}, audit) do
    Repo.transact(fn ->
      with {:ok, [habit]} <- lock_habits([id]),
           :ok <- check_seq(habit, seq) do
        update_body(habit, body, audit)
      end
    end)
  end

  defp update_body(%{body: body} = habit, body, _audit), do: {:ok, habit_view(habit)}

  defp update_body(habit, body, audit) do
    habit =
      habit
      |> Ecto.Changeset.change(
        body: body,
        content_seq: habit.content_seq + 1,
        confirmed_at: nil,
        confirmed_by: nil,
        embedding: nil,
        embedding_retry_at: nil
      )
      |> Repo.update!()

    with :ok <- Change.record(:habit, habit.id, "edited", version(habit), audit, approval(habit)) do
      {:ok, habit_view(habit)}
    end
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

  def temporary_skill(label_id, query),
    do: effective(label_id) |> SemanticRead.markdown(query, :habit)

  def search(%{label_id: label_id, q: query, limit: limit}) do
    with {:ok, ranked} <- effective(label_id) |> SemanticRead.rank(query, :habit, {:limit, limit}) do
      {:ok,
       Enum.map(
         ranked,
         &%{habit_id: &1.id, content_seq: &1.version, body: &1.text, score: &1.score}
       )}
    end
  end

  defp effective(label_id) do
    from(h in Habit, where: not is_nil(h.confirmed_at) and is_nil(h.archived_at))
    |> by_label(label_id)
    |> select([h], %{
      id: h.id,
      version: h.content_seq,
      text: h.body,
      embedding: h.embedding,
      confirmed_at: h.confirmed_at
    })
  end

  def confirm(%{id: id, expected_content_seq: seq}, audit) do
    Repo.transact(fn ->
      with {:ok, [habit]} <- lock_habits([id]),
           :ok <- check_seq(habit, seq) do
        confirm_current(habit, audit)
      end
    end)
  end

  defp confirm_current(%{confirmed_at: %DateTime{}} = habit, _audit),
    do: {:ok, Map.put(habit_view(habit), :status, "already_confirmed")}

  defp confirm_current(habit, audit) do
    habit =
      habit
      |> Ecto.Changeset.change(
        confirmed_at: DateTime.utc_now(),
        confirmed_by: audit[:actor_id],
        last_confirmed_content_seq: habit.content_seq
      )
      |> Repo.update!()

    with :ok <- Change.record(:habit, habit.id, "confirmed", version(habit), audit),
         :ok <- Skills.source_confirmed(habit) do
      {:ok, Map.put(habit_view(habit), :status, "confirmed")}
    end
  end

  defp check_seq(%{content_seq: seq}, seq), do: :ok

  defp check_seq(%{content_seq: actual}, _expected),
    do: {:error, {:knowledge_content_conflict, actual}}

  defp version(habit), do: %{"content_seq" => habit.content_seq}
  defp approval(habit), do: %{"expected_content_seq" => habit.content_seq}

  def archive(%{ids: ids, skill_id: skill_id}, audit) do
    Repo.transact(fn ->
      with {:ok, habits} <- lock_habits(ids),
           :ok <- verify_sources(habits, skill_id, audit) do
        attrs = [
          archived_at: DateTime.utc_now(),
          archived_by: audit.actor_id,
          archived_via: audit
        ]

        Enum.reduce_while(habits, {:ok, []}, fn habit, {:ok, archived} ->
          if habit.archived_at do
            {:cont, {:ok, [habit_view(habit) | archived]}}
          else
            updated = habit |> Ecto.Changeset.change(attrs) |> Repo.update!()

            case Change.record(:habit, habit.id, "archived", version(habit), audit) do
              :ok -> {:cont, {:ok, [habit_view(updated) | archived]}}
              error -> {:halt, error}
            end
          end
        end)
        |> case do
          {:ok, archived} -> {:ok, Enum.reverse(archived)}
          error -> error
        end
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

  defp verify_sources(_habits, nil, _audit), do: :ok
  defp verify_sources(habits, skill_id, _audit), do: Skills.verify_archive(habits, skill_id)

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
        :actor_id,
        :content_seq,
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
    view =
      skill
      |> Map.take([
        :id,
        :name,
        :artifact_ref,
        :actor_id,
        :content_seq,
        :recorded_at,
        :recorded_via,
        :approved_at
      ])
      |> Map.put(:approved, not is_nil(skill.approved_at))

    if Ecto.assoc_loaded?(skill.habits) do
      Map.put(view, :habits, skill.habits |> Enum.sort_by(& &1.id) |> Enum.map(&habit_view/1))
    else
      view
    end
  end
end
