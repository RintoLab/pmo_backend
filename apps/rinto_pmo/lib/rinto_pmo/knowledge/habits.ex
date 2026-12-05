defmodule RintoPMO.Knowledge.Habits do
  @moduledoc "Habit lifecycle and the provenance of published skills."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{Change, Habit, HabitLabel, Request, SemanticRead, Skills}

  alias RintoPMO.References.{Guard, Web}

  def register(attrs, audit) do
    {request_id, input} = Map.pop!(attrs, :request_id)

    Repo.transact(fn ->
      with {:ok, actor_id} <- Change.creator(audit) do
        request_registration(actor_id, request_id, input, audit)
      end
    end)
    |> Guard.unwrap_error()
  end

  defp request_registration(actor_id, request_id, input, audit) do
    Request.run("habit_register", "", request_id, input, fn ->
      normalized = Web.normalize_fields(input, [:body])

      with :ok <- Guard.bind_and_check(Repo, [], [normalized.body]) do
        create(actor_id, normalized, audit)
      end
    end)
  end

  defp create(actor_id, input, audit) do
    habit =
      Repo.insert!(%Habit{
        actor_id: actor_id,
        body: input.body,
        reference: input.reference,
        registered_at: DateTime.utc_now(),
        registered_via: Map.put(audit, :source, input.source)
      })

    with :ok <- Change.record(:habit, habit.id, "created", version(habit), audit, approval(habit)) do
      {:ok,
       %{"habit_id" => habit.id, "confirmed" => false, "archived" => false, "content_seq" => 1}}
    end
  end

  def update(%{id: id, expected_content_seq: seq, body: body}, audit) do
    Repo.transact(fn ->
      body = Web.normalize(body)

      with {:ok, [habit]} <- lock_habits([id]),
           :ok <- check_seq(habit, seq),
           :ok <- Guard.bind_and_check(Repo, [], [{habit.body, body}]) do
        update_body(habit, body, audit)
      end
    end)
    |> Guard.unwrap_error()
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

  def list_effective(label_id, query) do
    fields = [:id, :version, :text]

    with {:ok, rows} <- SemanticRead.match_all(effective(label_id), query, :habit, fields) do
      {:ok, Enum.map(rows, &%{id: &1.id, content_seq: &1.version, body: &1.text})}
    end
  end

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
    do: {:ok, confirmation_view(habit, "already_confirmed")}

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
      {:ok, confirmation_view(habit, "confirmed")}
    end
  end

  defp confirmation_view(habit, status) do
    habit
    |> habit_view()
    |> Map.take([:id, :content_seq, :confirmed, :confirmed_at, :confirmed_by, :archived])
    |> Map.put(:status, status)
  end

  defp check_seq(%{content_seq: seq}, seq), do: :ok

  defp check_seq(%{content_seq: actual}, _expected),
    do: {:error, {:knowledge_content_conflict, actual}}

  defp version(habit), do: %{"content_seq" => habit.content_seq}
  defp approval(habit), do: %{"expected_content_seq" => habit.content_seq}

  def archive(%{ids: ids, skill_id: skill_id}, audit) do
    Repo.transact(fn ->
      with {:ok, habits} <- lock_habits(ids),
           :ok <- verify_sources(habits, skill_id) do
        attrs = [
          archived_at: DateTime.utc_now(),
          archived_by: audit.actor_id,
          archived_via: audit
        ]

        Change.map_all(habits, &archive_habit(&1, attrs, audit))
      end
    end)
  end

  defp archive_habit(%{archived_at: %DateTime{}} = habit, _attrs, _audit),
    do: {:ok, habit_view(habit)}

  defp archive_habit(habit, attrs, audit) do
    updated = habit |> Ecto.Changeset.change(attrs) |> Repo.update!()

    with :ok <- Change.record(:habit, habit.id, "archived", version(habit), audit),
         do: {:ok, habit_view(updated)}
  end

  defp lock_habits(ids) do
    habits = Repo.all(from h in Habit, where: h.id in ^ids, order_by: h.id, lock: "FOR UPDATE")
    if length(habits) == length(ids), do: {:ok, habits}, else: {:error, :not_found}
  end

  defp verify_sources(_habits, nil), do: :ok
  defp verify_sources(habits, skill_id), do: Skills.verify_archive(habits, skill_id)

  defp by_state(query, _field, nil), do: query
  defp by_state(query, field, true), do: where(query, [h], not is_nil(field(h, ^field)))
  defp by_state(query, field, false), do: where(query, [h], is_nil(field(h, ^field)))

  defp by_label(query, nil), do: query

  defp by_label(query, label_id) do
    habits = from b in HabitLabel, where: b.label_id == ^label_id, select: b.habit_id
    where(query, [h], h.id in subquery(habits))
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
  end
end
