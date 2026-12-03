defmodule RintoPMO.Knowledge.Facts do
  @moduledoc "Project facts and their immutable candidate revisions."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{Fact, FactIndex, FactLabel, FactRevision, Request}
  alias RintoPMO.Projects.Project

  def register(%{project_id: project_id, request_id: request_id} = attrs, audit) do
    input = Map.drop(attrs, [:project_id, :request_id])

    Request.run("fact_register", project_id, request_id, input, fn ->
      with :ok <- project_exists(project_id) do
        now = DateTime.utc_now()

        fact = %Fact{
          project_id: project_id,
          subject: input.subject,
          applies_to: input.applies_to,
          registered_at: now,
          registered_via: audit
        }

        fact = Repo.insert!(fact)
        revision = insert_revision(fact.id, nil, input, now, audit)
        {:ok, %{"fact_id" => fact.id, "pending_revision_id" => revision.id}}
      end
    end)
  end

  def propose(%{project_id: project_id, id: id, request_id: request_id} = attrs, audit) do
    input = Map.take(attrs, [:base_revision_id, :statement, :evidence])

    Request.run("fact_propose_correction", project_id <> "/" <> id, request_id, input, fn ->
      with {:ok, fact} <- lock_fact(project_id, id),
           :ok <- active(fact),
           :ok <- check_current(fact, input.base_revision_id) do
        revision = insert_revision(id, input.base_revision_id, input, DateTime.utc_now(), audit)
        {:ok, %{"revision_id" => revision.id}}
      end
    end)
  end

  def confirm(%{
        project_id: project_id,
        id: id,
        revision_id: revision_id,
        expected_current_revision_id: expected
      }) do
    Repo.transact(fn ->
      with {:ok, fact} <- lock_fact(project_id, id),
           {:ok, revision} <- find_revision(fact, revision_id) do
        confirm_revision(fact, revision, expected)
      end
    end)
  end

  def archive(%{project_id: project_id, ids: ids}) do
    Repo.transact(fn ->
      facts =
        Repo.all(
          from f in Fact,
            where: f.project_id == ^project_id and f.id in ^ids,
            order_by: f.id,
            lock: "FOR UPDATE"
        )

      if length(facts) == length(ids) do
        {:ok, Enum.map(facts, &archive_fact(&1, DateTime.utc_now()))}
      else
        {:error, :not_found}
      end
    end)
  end

  def list(%{project_id: project_id, state: state, archived: archived}) do
    with :ok <- project_exists(project_id) do
      from(f in Fact, as: :fact, where: f.project_id == ^project_id)
      |> by_archive(archived)
      |> by_state(state)
      |> list_views()
    end
  end

  @spec list_library(String.t() | nil) :: {:ok, [map()]}
  def list_library(label_id) do
    from(f in Fact, as: :fact)
    |> by_label(label_id)
    |> list_views()
  end

  def show(%{project_id: project_id, id: id}) do
    query = from f in Fact, where: f.id == ^id and f.project_id == ^project_id

    case Repo.one(with_revisions(query)) do
      nil -> {:error, :not_found}
      fact -> {:ok, fact_view(fact)}
    end
  end

  def search(%{project_id: project_id, q: query, limit: limit}) do
    with :ok <- project_exists(project_id), do: FactIndex.search(project_id, query, limit)
  end

  def retry_embedding(%{project_id: project_id, id: id, revision_id: revision_id}) do
    Repo.transact(fn ->
      with {:ok, fact} <- lock_fact(project_id, id),
           :ok <- active(fact),
           {:ok, revision} <- find_revision(fact, revision_id),
           :ok <- check_current(fact, revision.id) do
        {:ok, FactIndex.retry(revision)}
      end
    end)
  end

  defp insert_revision(fact_id, base_id, input, now, audit) do
    Repo.insert!(%FactRevision{
      fact_id: fact_id,
      base_revision_id: base_id,
      statement: input.statement,
      evidence: input.evidence,
      proposed_at: now,
      proposed_via: audit
    })
  end

  defp confirm_revision(%Fact{current_revision_id: id} = fact, %{id: id} = revision, _) do
    {:ok, confirmation_view(fact, revision)}
  end

  defp confirm_revision(fact, revision, expected) do
    with :ok <- active(fact),
         :ok <- check_current(fact, expected),
         :ok <- check_current(fact, revision.base_revision_id),
         :ok <- unconfirmed(revision) do
      revision =
        revision
        |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now())
        |> Repo.update!()

      fact = fact |> Ecto.Changeset.change(current_revision_id: revision.id) |> Repo.update!()
      {:ok, confirmation_view(fact, revision)}
    end
  end

  defp unconfirmed(%{confirmed_at: nil}), do: :ok
  defp unconfirmed(_revision), do: {:error, :fact_revision_conflict}

  defp confirmation_view(fact, revision) do
    Map.take(revision, [:confirmed_at, :confirmed_by])
    |> Map.merge(%{fact_id: fact.id, current_revision_id: revision.id})
  end

  defp archive_fact(%{archived_at: nil} = fact, now) do
    fact
    |> Ecto.Changeset.change(archived_at: now, archived_via: %{channel: "http_api"})
    |> Repo.update!()
    |> archive_view()
  end

  defp archive_fact(fact, _now), do: archive_view(fact)

  defp archive_view(fact), do: Map.take(fact, [:id, :archived_at, :archived_by, :archived_via])

  defp find_revision(fact, id) do
    case Repo.get_by(FactRevision, fact_id: fact.id, id: id) do
      nil -> {:error, :not_found}
      revision -> {:ok, revision}
    end
  end

  defp lock_fact(project_id, id) do
    case Repo.one(
           from f in Fact, where: f.project_id == ^project_id and f.id == ^id, lock: "FOR UPDATE"
         ) do
      nil -> {:error, :not_found}
      fact -> {:ok, fact}
    end
  end

  defp active(%{archived_at: nil}), do: :ok
  defp active(_fact), do: {:error, :fact_archived}

  defp check_current(%{current_revision_id: current}, current), do: :ok

  defp check_current(%{current_revision_id: current}, _expected),
    do: {:error, {:fact_revision_conflict, current}}

  defp project_exists(id) do
    if Repo.exists?(where(Project, [p], p.id == ^id)), do: :ok, else: {:error, :not_found}
  end

  defp with_revisions(query) do
    from f in query,
      left_join: r in assoc(f, :revisions),
      order_by: r.id,
      preload: [revisions: r]
  end

  defp list_views(query) do
    facts = query |> order_by([f], f.id) |> with_revisions() |> Repo.all()
    {:ok, Enum.map(facts, &fact_view/1)}
  end

  defp by_label(query, nil), do: query

  defp by_label(query, label_id) do
    where(
      query,
      exists(
        from b in FactLabel,
          where: b.fact_id == parent_as(:fact).id and b.label_id == ^label_id
      )
    )
  end

  defp by_archive(query, nil), do: query
  defp by_archive(query, true), do: where(query, [f], not is_nil(f.archived_at))
  defp by_archive(query, false), do: where(query, [f], is_nil(f.archived_at))

  defp by_state(query, nil), do: query
  defp by_state(query, "confirmed"), do: where(query, [f], not is_nil(f.current_revision_id))

  defp by_state(query, "pending") do
    where(
      query,
      [f],
      is_nil(f.archived_at) and
        exists(
          from r in FactRevision,
            where: r.fact_id == parent_as(:fact).id and is_nil(r.confirmed_at),
            where:
              fragment(
                "? IS NOT DISTINCT FROM ?",
                r.base_revision_id,
                parent_as(:fact).current_revision_id
              ),
            select: 1
        )
    )
  end

  defp fact_view(fact) do
    revisions = Enum.map(fact.revisions, &revision_view(&1, fact))

    fact
    |> Map.take([
      :id,
      :project_id,
      :subject,
      :applies_to,
      :registered_at,
      :registered_via,
      :current_revision_id,
      :archived_at,
      :archived_by,
      :archived_via
    ])
    |> Map.merge(%{
      current: Enum.find(revisions, &(&1.state == "current")),
      pending: Enum.filter(revisions, &(&1.state == "pending")),
      history: Enum.reject(revisions, &(&1.state in ["pending", "current"]))
    })
  end

  defp revision_view(revision, fact) do
    revision
    |> Map.take([
      :id,
      :base_revision_id,
      :statement,
      :evidence,
      :proposed_at,
      :proposed_via,
      :confirmed_at,
      :confirmed_by
    ])
    |> Map.merge(%{state: revision_state(revision, fact), index: FactIndex.status(revision)})
  end

  defp revision_state(%{id: id}, %{current_revision_id: id}), do: "current"
  defp revision_state(%{confirmed_at: confirmed}, _) when not is_nil(confirmed), do: "historical"

  defp revision_state(%{base_revision_id: id}, %{current_revision_id: id, archived_at: nil}),
    do: "pending"

  defp revision_state(_, _), do: "stale"
end
