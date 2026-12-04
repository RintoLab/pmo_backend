defmodule RintoPMO.Knowledge.Facts do
  @moduledoc "Facts and their immutable candidate revisions."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{Change, Fact, FactIndex, FactLabel, FactRevision, Request}

  alias RintoPMO.References.{Guard, Web}

  @library_scope "library"

  def register(%{request_id: request_id} = attrs, audit) do
    input = Map.delete(attrs, :request_id)

    Repo.transact(fn ->
      with {:ok, actor_id} <- Change.creator(audit) do
        request_registration(actor_id, request_id, input, audit)
      end
    end)
    |> Guard.unwrap_error()
  end

  defp request_registration(actor_id, request_id, input, audit) do
    Request.run("fact_register", @library_scope, request_id, input, fn ->
      normalized = normalize_revision(input)

      with :ok <- Guard.bind_and_check(Repo, [], Guard.prose(normalized, [:statement, :evidence])) do
        create(%Fact{actor_id: actor_id}, normalized, audit)
      end
    end)
  end

  defp create(fact, input, audit) do
    now = DateTime.utc_now()

    fact =
      Repo.insert!(%{
        fact
        | subject: input.subject,
          applies_to: input.applies_to,
          registered_at: now,
          registered_via: audit
      })

    revision = insert_revision(fact.id, nil, input, now, audit)
    confirmation = approval_target(revision)

    with :ok <- Change.record(:fact, fact.id, "created", confirmation, audit, confirmation) do
      {:ok, %{"fact_id" => fact.id, "pending_revision_id" => revision.id}}
    end
  end

  def propose(%{id: id, request_id: request_id} = attrs, audit) do
    input = Map.take(attrs, [:base_revision_id, :statement, :evidence])

    Repo.transact(fn ->
      with {:ok, fact} <- lock_fact(id),
           do: request_candidate(fact, request_id, input, audit)
    end)
    |> Guard.unwrap_error()
  end

  defp request_candidate(fact, request_id, input, audit) do
    scope = @library_scope <> "/" <> fact.id

    Request.run("fact_propose_correction", scope, request_id, input, fn ->
      with :ok <- active(fact),
           :ok <- check_current(fact, input.base_revision_id),
           do: propose_current(fact, normalize_revision(input), audit)
    end)
  end

  defp normalize_revision(input), do: Web.normalize_fields(input, [:statement, :evidence])

  defp propose_current(fact, input, audit) do
    current = fact.current_revision_id

    existing =
      Repo.one(
        from r in FactRevision,
          where: r.fact_id == ^fact.id and r.statement == ^input.statement,
          where: fragment("? IS NOT DISTINCT FROM ?", r.evidence, type(^input.evidence, :string)),
          where:
            fragment("? IS NOT DISTINCT FROM ?", r.id, type(^current, UUIDv7)) or
              (is_nil(r.confirmed_at) and
                 fragment("? IS NOT DISTINCT FROM ?", r.base_revision_id, type(^current, UUIDv7))),
          order_by: [asc_nulls_last: r.confirmed_at, asc: r.id],
          limit: 1
      )

    case existing do
      nil ->
        previous = if current, do: Repo.get!(FactRevision, current), else: %{}

        with :ok <-
               Guard.bind_and_check(
                 Repo,
                 [],
                 Guard.prose(input, [:statement, :evidence], previous)
               ) do
          insert_candidate(fact, input, audit)
        end

      revision ->
        {:ok, %{"revision_id" => revision.id, "status" => "unchanged"}}
    end
  end

  defp insert_candidate(fact, input, audit) do
    revision =
      insert_revision(fact.id, input.base_revision_id, input, DateTime.utc_now(), audit)

    confirmation = approval_target(revision)

    with :ok <- Change.record(:fact, fact.id, "corrected", confirmation, audit, confirmation) do
      {:ok, %{"revision_id" => revision.id}}
    end
  end

  def confirm(
        %{id: id, revision_id: revision_id, expected_current_revision_id: expected},
        audit
      ) do
    Repo.transact(fn ->
      with {:ok, fact} <- lock_fact(id),
           {:ok, revision} <- find_revision(fact, revision_id) do
        confirm_revision(fact, revision, expected, audit)
      end
    end)
  end

  def archive(%{ids: ids}, audit) do
    Repo.transact(fn ->
      facts = Repo.all(from f in Fact, where: f.id in ^ids, order_by: f.id, lock: "FOR UPDATE")

      if length(facts) == length(ids) do
        now = DateTime.utc_now()
        Change.map_all(facts, &archive_fact(&1, now, audit))
      else
        {:error, :not_found}
      end
    end)
  end

  def list(filters) do
    from(f in Fact, as: :fact)
    |> by_label(Map.get(filters, :label_id))
    |> by_archive(Map.get(filters, :archived))
    |> by_confirmation(Map.get(filters, :confirmed))
    |> list_views()
  end

  def show(%{id: id}) do
    query = from f in Fact, where: f.id == ^id

    case Repo.one(with_revisions(query)) do
      nil -> {:error, :not_found}
      fact -> {:ok, fact_view(fact)}
    end
  end

  def search(%{q: query, limit: limit, label_id: label_id}),
    do: FactIndex.search(label_id, query, limit)

  def retry_embedding(%{id: id, revision_id: revision_id}) do
    Repo.transact(fn ->
      with {:ok, fact} <- lock_fact(id),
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

  defp confirm_revision(
         %Fact{current_revision_id: id} = fact,
         %{id: id, base_revision_id: expected} = revision,
         expected,
         _audit
       ) do
    {:ok, confirmation_view(fact, revision, "already_confirmed")}
  end

  defp confirm_revision(fact, revision, expected, audit) do
    with :ok <- active(fact),
         :ok <- check_current(fact, expected),
         :ok <- check_current(fact, revision.base_revision_id),
         :ok <- unconfirmed(revision) do
      revision =
        revision
        |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now(), confirmed_by: audit[:actor_id])
        |> Repo.update!()

      fact = fact |> Ecto.Changeset.change(current_revision_id: revision.id) |> Repo.update!()

      with :ok <- Change.record(:fact, fact.id, "confirmed", approval_target(revision), audit) do
        {:ok, confirmation_view(fact, revision, "confirmed")}
      end
    end
  end

  defp unconfirmed(%{confirmed_at: nil}), do: :ok
  defp unconfirmed(_revision), do: {:error, :fact_revision_conflict}

  defp confirmation_view(fact, revision, status) do
    Map.take(revision, [:confirmed_at, :confirmed_by])
    |> Map.merge(%{fact_id: fact.id, current_revision_id: revision.id, status: status})
  end

  defp approval_target(revision) do
    %{"revision_id" => revision.id, "expected_current_revision_id" => revision.base_revision_id}
  end

  defp archive_fact(%{archived_at: nil} = fact, now, audit) do
    fact =
      fact
      |> Ecto.Changeset.change(
        archived_at: now,
        archived_by: audit[:actor_id],
        archived_via: audit
      )
      |> Repo.update!()

    version = %{"current_revision_id" => fact.current_revision_id}

    with :ok <- Change.record(:fact, fact.id, "archived", version, audit),
         do: {:ok, archive_view(fact)}
  end

  defp archive_fact(fact, _now, _audit), do: {:ok, archive_view(fact)}

  defp archive_view(fact), do: Map.take(fact, [:id, :archived_at, :archived_by, :archived_via])

  defp find_revision(fact, id) do
    case Repo.get_by(FactRevision, fact_id: fact.id, id: id) do
      nil -> {:error, :not_found}
      revision -> {:ok, revision}
    end
  end

  defp lock_fact(id) do
    query = from f in Fact, where: f.id == ^id, lock: "FOR UPDATE"

    case Repo.one(query) do
      nil -> {:error, :not_found}
      fact -> {:ok, fact}
    end
  end

  defp active(%{archived_at: nil}), do: :ok
  defp active(_fact), do: {:error, :fact_archived}

  defp check_current(%{current_revision_id: current}, current), do: :ok

  defp check_current(%{current_revision_id: current}, _expected),
    do: {:error, {:fact_revision_conflict, current}}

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

  defp by_confirmation(query, nil), do: query

  defp by_confirmation(query, true),
    do: where(query, [f], not is_nil(f.current_revision_id))

  defp by_confirmation(query, false),
    do: where(query, [f], is_nil(f.current_revision_id))

  defp by_archive(query, nil), do: query
  defp by_archive(query, true), do: where(query, [f], not is_nil(f.archived_at))
  defp by_archive(query, false), do: where(query, [f], is_nil(f.archived_at))

  defp fact_view(fact) do
    revisions = Enum.map(fact.revisions, &revision_view(&1, fact))

    fact
    |> Map.take([
      :id,
      :actor_id,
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
