defmodule RintoPMO.Knowledge.Skills do
  @moduledoc "Approval and confirmed source coverage of the latest skill artifact."
  use RintoPMO, :context

  alias RintoPMO.EventBus
  alias RintoPMO.Knowledge.{Change, Fact, FactRevision, Request, Skill, SkillLabel, SkillSource}

  alias RintoPMO.References.{Guard, Web}

  def submit(%{request_id: request_id} = attrs, audit) do
    input = Map.delete(attrs, :request_id)

    Request.run("skill_submit", "", request_id, input, fn ->
      normalized = Web.normalize_fields(input, [:body])

      with {:ok, actor_id} <- Change.creator(audit),
           :ok <- lock_source_versions(input.sources),
           :ok <- Guard.bind_and_check(Repo, [], [normalized.body]) do
        insert_candidate(normalized, actor_id, audit)
      end
    end)
    |> Guard.unwrap_error()
  end

  defp insert_candidate(input, actor_id, audit) do
    now = DateTime.utc_now()
    ref = artifact_ref(input)

    {count, _} =
      Repo.insert_all(
        Skill,
        [
          %{
            id: UUIDv7.generate(),
            actor_id: actor_id,
            name: input.name,
            body: input.body,
            artifact_ref: ref,
            content_seq: 1,
            recorded_at: now,
            recorded_via: audit
          }
        ],
        conflict_target: :artifact_ref,
        on_conflict: :nothing
      )

    skill = Repo.one!(from s in Skill, where: s.artifact_ref == ^ref, lock: "FOR UPDATE")

    case count do
      1 ->
        put_sources(skill, input.sources, audit)

        with :ok <-
               Change.record(:skill, skill.id, "created", version(skill), audit, approval(skill)) do
          {:ok, registration(skill)}
        end

      0 ->
        if declarations(skill.id) == input.sources,
          do: {:ok, registration(skill)},
          else: {:error, :skill_artifact_conflict}
    end
  end

  def update(%{id: id, expected_content_seq: seq} = input, audit) do
    Repo.transact(fn ->
      normalized = Web.normalize_fields(input, [:body])

      with :ok <- lock_source_versions(input.sources),
           {:ok, skill} <- lock_skill(id),
           :ok <- check_seq(skill, seq),
           :ok <- Guard.bind_and_check(Repo, [], [{skill.body, normalized.body}]) do
        update_candidate(skill, normalized, audit)
      end
    end)
    |> Guard.unwrap_error()
  end

  defp update_candidate(skill, input, audit) do
    ref = artifact_ref(input)
    current_sources = declarations(skill.id)

    if skill.artifact_ref == ref and current_sources == input.sources do
      {:ok, view(skill)}
    else
      update_artifact(skill, input, ref, audit)
    end
  end

  defp update_artifact(skill, input, ref, audit) do
    changed =
      skill
      |> Ecto.Changeset.change(
        name: input.name,
        body: input.body,
        artifact_ref: ref,
        content_seq: skill.content_seq + 1,
        approved_at: nil,
        approved_by: nil
      )
      |> Ecto.Changeset.unique_constraint(:artifact_ref, name: :skill_records_artifact_ref_index)
      |> Repo.update()

    with {:ok, skill} <- changed,
         :ok <- replace_sources(skill, input.sources, audit),
         :ok <- Change.record(:skill, skill.id, "edited", version(skill), audit, approval(skill)) do
      {:ok, view(skill)}
    end
  end

  def confirm(%{id: id, expected_content_seq: seq}, audit) do
    Repo.transact(fn ->
      with {:ok, skill} <- lock_skill(id),
           :ok <- check_seq(skill, seq) do
        confirm_current(skill, audit)
      end
    end)
  end

  defp confirm_current(%{approved_at: %DateTime{}} = skill, _audit),
    do: {:ok, confirmation(skill, "already_confirmed")}

  defp confirm_current(skill, audit) do
    skill =
      skill
      |> Ecto.Changeset.change(approved_at: DateTime.utc_now(), approved_by: audit[:actor_id])
      |> Repo.update!()

    with :ok <- Change.record(:skill, skill.id, "confirmed", version(skill), audit) do
      {:ok, confirmation(skill, "confirmed")}
    end
  end

  def review_source(
        %{id: id, habit_id: habit_id, expected_content_seq: seq, habit_content_seq: habit_seq},
        audit
      ) do
    Repo.transact(fn ->
      with :ok <- lock_source_versions([%{habit_id: habit_id, content_seq: habit_seq}]),
           {:ok, skill} <- lock_skill(id),
           :ok <- check_seq(skill, seq),
           %SkillSource{} = source <- Repo.get_by(SkillSource, skill_id: id, habit_id: habit_id) do
        review_current_source(skill, source, habit_seq, audit)
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  defp review_current_source(skill, %{covered_content_seq: seq}, seq, _audit),
    do: {:ok, view(skill)}

  defp review_current_source(skill, source, seq, audit) do
    source
    |> Ecto.Changeset.change(covered_content_seq: seq)
    |> Repo.update!()

    version =
      version(skill)
      |> Map.merge(%{"habit_id" => source.habit_id, "habit_content_seq" => seq})

    with :ok <- Change.record(:skill, skill.id, "source_reviewed", version, audit),
         do: {:ok, view(skill)}
  end

  # Called with the habit row locked, only on first confirmation of this seq.
  # Reviewing or attaching a source takes the same habit lock before the skill.
  def source_confirmed(habit) do
    from(src in SkillSource,
      join: skill in Skill,
      on: skill.id == src.skill_id,
      where: src.habit_id == ^habit.id,
      where: src.covered_content_seq < ^habit.content_seq,
      select: src.skill_id
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn id, :ok ->
      event_id = "#{id}/#{habit.id}/#{habit.content_seq}"

      payload = %{
        "resource_id" => id,
        "change" => "source_review_needed",
        "habit_id" => habit.id,
        "habit_content_seq" => habit.content_seq
      }

      case EventBus.record_knowledge(event_id, "skill.source_review_needed", payload) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc "An archived-as-covered habit must match approved, complete coverage of that version."
  def verify_archive(habits, id) do
    case lock_skill(id) do
      {:ok, %Skill{approved_at: %DateTime{}}} -> verify_coverage(habits, id)
      {:ok, _pending} -> {:error, :skill_source_conflict}
      error -> error
    end
  end

  defp verify_coverage(habits, id) do
    sources = Map.new(declarations(id), &{&1.habit_id, &1})

    confirmed = confirmed_sequences(habits)

    if Enum.all?(habits, &covered?(sources[&1.id], confirmed[&1.id])),
      do: :ok,
      else: {:error, :skill_source_conflict}
  end

  defp covered?(%{fully_covered: true, content_seq: seq}, seq) when is_integer(seq), do: true
  defp covered?(_source, _seq), do: false

  def list(label_id, include_pending) do
    Skill
    |> by_label(label_id)
    |> by_approval(include_pending)
    |> order_by([s], s.id)
    |> Repo.all()
    |> Enum.map(&view/1)
  end

  def show(id, include_pending) do
    query =
      from(s in Skill, where: s.id == ^id)
      |> by_approval(include_pending)

    case Repo.one(query) do
      nil -> {:error, :not_found}
      skill -> {:ok, Map.merge(view(skill), %{body: skill.body, sources: source_views(skill)})}
    end
  end

  defp source_views(skill) do
    latest =
      from r in FactRevision,
        where: r.fact_id == parent_as(:habit).id,
        order_by: [desc: r.habit_content_seq],
        limit: 1,
        select: %{seq: r.habit_content_seq}

    Repo.all(
      from s in SkillSource,
        join: h in Fact,
        as: :habit,
        on: h.id == s.habit_id and h.type == :habit,
        inner_lateral_join: l in subquery(latest),
        on: true,
        left_join: current in FactRevision,
        on: current.id == h.current_revision_id,
        where: s.skill_id == ^skill.id,
        order_by: s.habit_id,
        select: %{
          habit_id: s.habit_id,
          content_seq: s.covered_content_seq,
          fully_covered: s.fully_covered,
          latest_content_seq: l.seq,
          review_needed:
            fragment(
              "? IS NOT NULL AND ? IS DISTINCT FROM ?",
              coalesce(current.habit_content_seq, h.habit_last_legacy_confirmed_seq),
              s.covered_content_seq,
              coalesce(current.habit_content_seq, h.habit_last_legacy_confirmed_seq)
            )
        }
    )
  end

  defp by_label(query, nil), do: query

  defp by_label(query, label_id) do
    skills = from b in SkillLabel, where: b.label_id == ^label_id, select: b.skill_id
    where(query, [s], s.id in subquery(skills))
  end

  defp by_approval(query, true), do: query
  defp by_approval(query, _), do: where(query, [s], not is_nil(s.approved_at))

  defp lock_skill(id) do
    case Repo.one(from s in Skill, where: s.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      skill -> {:ok, skill}
    end
  end

  defp lock_source_versions(sources) do
    ids = Enum.map(sources, & &1.habit_id)

    confirmed =
      from(h in Fact.of_type(:habit), where: h.id in ^ids, order_by: h.id, lock: "FOR UPDATE")
      |> Repo.all()
      |> confirmed_sequences()

    if Enum.all?(sources, &confirmed_source?(&1, confirmed)),
      do: :ok,
      else: {:error, :skill_source_conflict}
  end

  defp confirmed_source?(%{habit_id: id, content_seq: seq}, confirmed) do
    Map.fetch(confirmed, id) == {:ok, seq}
  end

  defp confirmed_sequences(habits) do
    ids = Enum.map(habits, & &1.current_revision_id) |> Enum.reject(&is_nil/1)

    Repo.all(
      from r in FactRevision, where: r.id in ^ids, select: {r.fact_id, r.habit_content_seq}
    )
    |> Map.new()
  end

  defp declarations(id) do
    Repo.all(
      from src in SkillSource,
        where: src.skill_id == ^id,
        order_by: src.habit_id,
        select: %{
          habit_id: src.habit_id,
          content_seq: src.covered_content_seq,
          fully_covered: src.fully_covered
        }
    )
  end

  defp replace_sources(skill, sources, audit) do
    Repo.delete_all(from s in SkillSource, where: s.skill_id == ^skill.id)
    put_sources(skill, sources, audit)
  end

  defp put_sources(skill, sources, audit) do
    now = DateTime.utc_now()

    rows =
      Enum.map(sources, fn source ->
        %{
          skill_id: skill.id,
          habit_id: source.habit_id,
          covered_content_seq: source.content_seq,
          fully_covered: source.fully_covered,
          recorded_at: now,
          recorded_via: audit
        }
      end)

    Repo.insert_all(SkillSource, rows)
    :ok
  end

  defp check_seq(%{content_seq: seq}, seq), do: :ok

  defp check_seq(%{content_seq: actual}, _expected),
    do: {:error, {:knowledge_content_conflict, actual}}

  defp artifact_ref(%{body: body, name: name}),
    do:
      "sha256:" <> Base.encode16(:crypto.hash(:sha256, JSON.encode!([name, body])), case: :lower)

  defp approval(skill), do: %{"expected_content_seq" => skill.content_seq}

  defp version(skill),
    do: %{"content_seq" => skill.content_seq, "artifact_ref" => skill.artifact_ref}

  defp registration(skill), do: %{"skill_id" => skill.id, "content_seq" => skill.content_seq}

  defp confirmation(skill, status) do
    %{
      skill_id: skill.id,
      content_seq: skill.content_seq,
      approved_at: skill.approved_at,
      approved_by: skill.approved_by,
      status: status
    }
  end

  defp view(skill) do
    skill
    |> Map.take([
      :id,
      :actor_id,
      :name,
      :artifact_ref,
      :content_seq,
      :approved_at,
      :approved_by,
      :recorded_at,
      :recorded_via
    ])
    |> Map.put(:approved, not is_nil(skill.approved_at))
  end
end
