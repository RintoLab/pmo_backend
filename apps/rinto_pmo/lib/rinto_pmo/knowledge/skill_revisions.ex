defmodule RintoPMO.Knowledge.SkillRevisions do
  @moduledoc "Effective Skill revisions and their immutable Fact/Habit references."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{
    Change,
    Fact,
    FactRevision,
    Input,
    Labels,
    Skill,
    SkillFiles,
    SkillLabel,
    SkillRevision,
    SkillRevisionFile,
    SkillRevisionSource
  }

  alias RintoPMO.References.{Guard, Web}

  @file_batch_size 1_000

  @doc "Creates an effective first revision or appends against the explicit current revision."
  def create(attrs, audit) do
    with {:ok, input} <- parse_create(attrs) do
      Repo.transact(fn -> write_revision(input, audit) end)
      |> Guard.unwrap_error()
    end
  end

  defp write_revision(input, audit) do
    with {:ok, actor_id} <- Change.creator(audit),
         {:ok, skill, base} <- write_target(input, actor_id, audit),
         :ok <- check_sources(input.sources) do
      persist(skill, base, input, audit)
    end
  end

  defp parse_create(attrs) do
    with {:ok, files} <- parse_files(Map.fetch(attrs, :files)),
         {:ok, input} <-
           Input.parse(Map.delete(attrs, :files),
             skill_id: {:default, :id, nil},
             base_revision_id: {:default, :id, nil},
             name: {:nonblank, 512},
             summary: {:nonblank, 2_048},
             body: :nonblank,
             sources: {:default, :skill_revision_sources, []}
           ) do
      input = Map.put(input, :files, files)

      case input do
        %{skill_id: nil, base_revision_id: nil} ->
          {:ok, input}

        %{skill_id: id, base_revision_id: base} when is_binary(id) and is_binary(base) ->
          {:ok, input}

        _ ->
          Input.invalid(:base_revision_id, "requires skill_id and vice versa")
      end
    end
  end

  defp parse_files(:error), do: {:ok, :inherit}
  defp parse_files({:ok, files}), do: SkillFiles.parse(files)

  defp write_target(%{skill_id: nil}, actor_id, audit) do
    skill = %Skill{actor_id: actor_id, recorded_at: DateTime.utc_now(), recorded_via: audit}
    with {:ok, skill} <- Repo.insert(skill), do: {:ok, skill, nil}
  end

  defp write_target(%{skill_id: id, base_revision_id: expected}, _actor_id, _audit) do
    # Lock just the root row. Read the immutable base after acquiring the lock,
    # so a writer that waited sees the winner's current pointer.
    case Repo.one(from s in Skill, where: s.id == ^id, lock: "FOR UPDATE") do
      %Skill{current_revision_id: ^expected} = skill ->
        {:ok, skill, Repo.get!(SkillRevision, expected)}

      %Skill{current_revision_id: actual} when not is_nil(actual) ->
        {:error, {:skill_revision_conflict, %{current_revision_id: actual}}}

      _ ->
        {:error, :not_found}
    end
  end

  defp check_sources([]), do: :ok

  defp check_sources(sources) do
    ids = Enum.map(sources, & &1.source_revision_id)

    entries =
      from(r in FactRevision, where: r.id in ^ids, select: {r.id, r.fact_id})
      |> Repo.all()
      |> Map.new()

    if Enum.all?(sources, &(entries[&1.source_revision_id] == &1.source_id)),
      do: :ok,
      else: {:error, :skill_source_conflict}
  end

  defp persist(skill, base, input, audit) do
    %{name: name, summary: summary, body: body} = Web.normalize_fields(input, [:body])
    seq = if base, do: base.content_seq + 1, else: 1

    revision = %SkillRevision{
      skill_id: skill.id,
      content_seq: seq,
      name: name,
      summary: summary,
      body: body
    }

    with :ok <- Guard.bind_and_check(Repo, [], [{base && base.body, body}]),
         {:ok, revision} <- Repo.insert(revision),
         :ok <- put_current(skill, revision, input),
         :ok <-
           Change.record(
             :skill,
             skill.id,
             "revision_created",
             %{"revision_id" => revision.id, "content_seq" => seq},
             audit
           ) do
      {:ok, %{id: skill.id, revision_id: revision.id, content_seq: seq}}
    end
  end

  defp put_current(skill, revision, input) do
    rows = Enum.map(input.sources, &Map.put(&1, :skill_revision_id, revision.id))
    Repo.insert_all(SkillRevisionSource, rows)
    put_files(revision.id, input.base_revision_id, input.files)

    with {:ok, _} <- Repo.update(Ecto.Changeset.change(skill, current_revision_id: revision.id)),
         do: :ok
  end

  defp put_files(_id, nil, :inherit), do: :ok

  defp put_files(id, base_id, :inherit) do
    # Copy from the locked, verified base in one INSERT ... SELECT.
    copy =
      from f in SkillRevisionFile,
        where: f.skill_revision_id == ^base_id,
        select: %{
          skill_revision_id: type(^id, UUIDv7),
          path: f.path,
          normalized_path: f.normalized_path,
          content: f.content
        }

    Repo.insert_all(SkillRevisionFile, copy)
  end

  defp put_files(id, _base_id, files) do
    files
    |> Enum.chunk_every(@file_batch_size)
    |> Enum.each(fn batch ->
      Repo.insert_all(SkillRevisionFile, Enum.map(batch, &Map.put(&1, :skill_revision_id, id)))
    end)
  end

  @doc "Returns one summary per effective Skill, without selecting any revision body."
  def list(attrs) do
    with {:ok, filters} <- parse_filters(attrs) do
      query =
        from([s, r] in effective(),
          order_by: s.id,
          select: %{
            id: s.id,
            revision_id: r.id,
            content_seq: r.content_seq,
            name: r.name,
            summary: r.summary
          }
        )

      {:ok, query |> filter_labels(filters) |> Repo.all()}
    end
  end

  defp parse_filters(attrs) do
    with {:ok, filters} <-
           Input.parse(attrs,
             label_ids: {:default, :ids, nil},
             label_match: {:default, {:enum, ~w(all any)}, "all"}
           ) do
      if is_nil(filters.label_ids) and Map.has_key?(attrs, :label_match),
        do: Input.invalid(:label_match, "requires label_ids"),
        else: {:ok, filters}
    end
  end

  defp filter_labels(query, %{label_ids: nil}), do: query

  defp filter_labels(query, %{label_ids: ids, label_match: match}) do
    bindings =
      from(b in SkillLabel, where: b.label_id in ^ids, group_by: b.skill_id, select: b.skill_id)

    matching =
      if match == "all", do: having(bindings, [b], count() == ^length(ids)), else: bindings

    where(query, [s, _r], s.id in subquery(matching))
  end

  @doc "Reads the current version and optionally its history, newest first."
  def show(attrs) do
    with {:ok, %{id: id, include_revisions: include?}} <-
           Input.parse(attrs, id: :id, include_revisions: {:default, :boolean, false}),
         %SkillRevision{} = current <-
           Repo.one(from [s, r] in effective(), where: s.id == ^id, select: r),
         {:ok, labels} <- Labels.list_for(:skill, id) do
      rows = if include?, do: history(current), else: [current]
      [latest | _] = revisions = revision_details(rows)
      result = Map.merge(latest, %{id: id, labels: labels})

      {:ok, if(include?, do: Map.put(result, :revisions, revisions), else: result)}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp history(current) do
    # A concurrent append must not appear in the history of an older current view.
    Repo.all(
      from r in SkillRevision,
        where: r.skill_id == ^current.skill_id and r.content_seq <= ^current.content_seq,
        order_by: [desc: r.content_seq]
    )
  end

  defp revision_details(revisions) do
    ids = Enum.map(revisions, & &1.id)

    files =
      Repo.all(
        from f in SkillRevisionFile,
          where: f.skill_revision_id in ^ids,
          select: {f.skill_revision_id, %{path: f.path, content: f.content}}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    sources =
      Repo.all(
        from src in SkillRevisionSource,
          join: entry in Fact,
          on: entry.id == src.source_id,
          where: src.skill_revision_id in ^ids,
          order_by: [src.source_id, src.source_revision_id],
          select:
            {src.skill_revision_id,
             %{
               type: entry.type,
               source_id: src.source_id,
               source_revision_id: src.source_revision_id
             }}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Enum.map(revisions, fn r ->
      r
      |> Map.take([:content_seq, :name, :summary, :body])
      |> Map.merge(%{
        revision_id: r.id,
        sources: Map.get(sources, r.id, []),
        files: Enum.sort_by(Map.get(files, r.id, []), & &1.path)
      })
    end)
  end

  def label(operation, attrs, audit) when operation in [:bind, :unbind] do
    with {:ok, %{id: id, label_id: label_id}} <- Input.parse(attrs, id: :id, label_id: :id),
         true <- Repo.exists?(from [s, _r] in effective(), where: s.id == ^id) do
      case operation do
        :bind -> Labels.bind(:skill, id, {:id, label_id}, audit)
        :unbind -> Labels.unbind(:skill, id, label_id, audit)
      end
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp effective,
    do: from(s in Skill, join: r in SkillRevision, on: r.id == s.current_revision_id)
end
