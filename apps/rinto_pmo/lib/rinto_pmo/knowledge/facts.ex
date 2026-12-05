defmodule RintoPMO.Knowledge.Facts do
  @moduledoc "Fact writes, serialized on the stable fact identity."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{
    Change,
    Fact,
    FactEmbedding,
    FactExploration,
    FactIndex,
    FactReads,
    FactRevision,
    Input,
    Request
  }

  alias RintoPMO.References.{Guard, Web}

  @library_scope "library"
  @snapshot [:subject, :applies_to, :statement, :evidence]
  @review_target [id: :id, revision_id: :id]
  @request_id {:nonblank, 128}
  @evidence {:nullable, {:text, 65_536}}
  @content [subject: {:nonblank, 512}, statement: {:nonblank, 8_192}]
  @optional_content [applies_to: {:nullable, {:text, 1_024}}, evidence: @evidence]

  defdelegate list(filters \\ %{}), to: FactReads
  defdelegate show(input), to: FactReads
  defdelegate list_candidates(filters \\ %{}), to: FactReads
  defdelegate approval(input), to: FactReads
  defdelegate management_list(filters), to: FactReads
  defdelegate management_show(input), to: FactReads

  def register(attrs, audit) do
    fields = @content ++ @optional_content ++ [request_id: @request_id]

    with {:ok, %{request_id: request_id} = attrs} <-
           Input.parse(attrs, present(attrs, fields, @optional_content)) do
      input = snapshot(attrs)

      Repo.transact(fn -> register_request(request_id, input, audit) end)
      |> unwrap_write_error()
    end
  end

  defp register_request(request_id, input, audit) do
    with {:ok, actor_id} <- Change.creator(audit) do
      Request.run("fact_register", @library_scope, request_id, input, fn ->
        create(actor_id, normalize(input), audit)
      end)
    end
  end

  defp create(actor_id, input, audit) do
    fact =
      Repo.insert!(%Fact{
        actor_id: actor_id,
        registered_at: DateTime.utc_now(),
        registered_via: audit
      })

    with {:ok, revision} <- submit(fact, %{}, input, "created", audit) do
      {:ok, %{"fact_id" => fact.id, "pending_revision_id" => revision.id}}
    end
  end

  def propose(attrs, audit) do
    required = [id: :id, base_revision_id: {:nullable, :id}, request_id: @request_id]

    with {:ok, %{id: id, request_id: request_id} = attrs} <-
           Input.parse(attrs, required ++ correction_fields(attrs)) do
      input = Map.drop(attrs, [:id, :request_id])

      Repo.transact(fn -> propose_request(id, request_id, input, audit) end)
      |> unwrap_write_error()
    end
  end

  # Without a confirmed snapshot to inherit, resubmission requires subject
  # and statement; the rejected revision is not a source of content.
  defp correction_fields(%{base_revision_id: nil} = attrs),
    do: @content ++ present(attrs, @optional_content, @optional_content)

  defp correction_fields(attrs) do
    content = @content ++ @optional_content
    present(attrs, content, content)
  end

  defp propose_request(id, request_id, input, audit) do
    with {:ok, fact} <- lock_fact(id) do
      Request.run("fact_propose_correction", @library_scope <> "/" <> id, request_id, input, fn ->
        propose_current(fact, input, audit)
      end)
    end
  end

  defp propose_current(fact, input, audit) do
    with :ok <- active(fact),
         :ok <- check_current(fact, input.base_revision_id),
         {:ok, base, content} <- correction_snapshot(fact, input) do
      propose_snapshot(fact, base, content, audit)
    end
  end

  defp correction_snapshot(fact, %{base_revision_id: nil} = input) do
    rejected =
      from r in FactRevision,
        where: r.fact_id == ^fact.id and is_nil(r.base_revision_id) and r.status == :rejected

    if Repo.exists?(rejected) do
      {:ok, nil, input |> snapshot() |> normalize()}
    else
      conflict(fact, nil)
    end
  end

  defp correction_snapshot(fact, %{base_revision_id: id} = input) do
    with {:ok, base} <- find_revision(fact, id) do
      content = Map.merge(snapshot(base), input |> normalize() |> Map.take(@snapshot))
      {:ok, base, content}
    end
  end

  defp propose_snapshot(fact, base, content, audit, event_extra \\ %{}) do
    pending = fact.pending_revision_id && Repo.get!(FactRevision, fact.pending_revision_id)

    cond do
      not is_nil(base) and content == snapshot(base) ->
        unchanged(base)

      pending && content == snapshot(pending) ->
        unchanged(pending)

      true ->
        with {:ok, revision} <-
               submit(fact, base || %{}, content, "corrected", audit, event_extra) do
          {:ok, %{"revision_id" => revision.id}}
        end
    end
  end

  defp unchanged(revision), do: {:ok, %{"revision_id" => revision.id, "status" => "unchanged"}}

  defp snapshot(attrs),
    do: Map.merge(%{applies_to: nil, evidence: nil}, Map.take(attrs, @snapshot))

  defp normalize(attrs), do: Web.normalize_fields(attrs, @snapshot)

  defp present(attrs, fields, optional),
    do:
      Enum.reject(fields, fn {key, _} ->
        Keyword.has_key?(optional, key) and not Map.has_key?(attrs, key)
      end)

  defp submit(fact, previous, input, action, audit, event_extra \\ %{}) do
    # Keep the upstream Fact rule: only new attachment references are bound and
    # checked, not other resource types in the additional prose fields.
    with :ok <- Guard.bind_and_check(Repo, [], Guard.prose(input, @snapshot, previous)) do
      persist_revision(fact, input, action, audit, event_extra)
    end
  end

  defp persist_revision(fact, input, action, audit, event_extra) do
    revision =
      Repo.insert!(
        struct!(
          FactRevision,
          Map.merge(input, %{
            fact_id: fact.id,
            base_revision_id: fact.current_revision_id,
            proposed_at: DateTime.utc_now(),
            proposed_via: audit
          })
        )
      )

    fact = update_fact(fact, pending_revision_id: revision.id)
    version = version(fact, revision) |> Map.merge(event_extra)

    confirmation = %{
      "revision_id" => revision.id,
      "expected_current_revision_id" => revision.base_revision_id
    }

    with {:ok, _job} <- FactEmbedding.enqueue(revision.id),
         :ok <- Change.record(:fact, fact.id, action, version, audit, confirmation) do
      {:ok, revision}
    end
  end

  def confirm(attrs, audit) do
    with {:ok, attrs} <-
           Input.parse(attrs, @review_target ++ [expected_current_revision_id: {:nullable, :id}]) do
      review(attrs, :confirmed, audit)
    end
  end

  def reject(attrs, audit) do
    with {:ok, attrs} <- Input.parse(attrs, @review_target), do: review(attrs, :rejected, audit)
  end

  defp review(attrs, status, audit) do
    transact_target(attrs.id, attrs.revision_id, fn fact, revision ->
      expected = Map.get(attrs, :expected_current_revision_id, revision.base_revision_id)

      if revision.status == status and expected == revision.base_revision_id do
        {:ok, review_result(fact, revision, true)}
      else
        decide(fact, revision, expected, status, audit)
      end
    end)
  end

  defp decide(fact, revision, expected, status, audit) do
    with :ok <- reviewable(fact, revision, expected) do
      revision =
        revision
        |> Ecto.Changeset.change(
          status: status,
          reviewed_at: DateTime.utc_now(),
          reviewed_by: audit[:actor_id]
        )
        |> Repo.update!()

      current = if status == :confirmed, do: revision.id, else: fact.current_revision_id
      fact = update_fact(fact, current_revision_id: current, pending_revision_id: nil)

      with :ok <-
             Change.record(:fact, fact.id, Atom.to_string(status), version(fact, revision), audit) do
        {:ok, review_result(fact, revision, false)}
      end
    end
  end

  defp review_result(fact, revision, replay) do
    status =
      if replay and revision.status == :confirmed,
        do: "already_confirmed",
        else: Atom.to_string(revision.status)

    result = %{
      fact_id: fact.id,
      revision_id: revision.id,
      current_revision_id: fact.current_revision_id,
      pending_revision_id: fact.pending_revision_id,
      status: status,
      reviewed_at: revision.reviewed_at,
      reviewed_by: revision.reviewed_by
    }

    if revision.status == :confirmed do
      Map.merge(result, %{confirmed_at: revision.reviewed_at, confirmed_by: revision.reviewed_by})
    else
      result
    end
  end

  def request_exploration(attrs, audit) do
    fields = @review_target ++ [request_id: @request_id, question: {:nonblank, 8_192}]

    with {:ok, attrs} <- Input.parse(attrs, fields) do
      request_target(
        attrs.id,
        attrs.revision_id,
        "fact_exploration_request",
        attrs.request_id,
        attrs,
        fn fact, revision ->
          request_exploration(fact, revision, attrs.question, audit)
        end
      )
    end
  end

  defp request_exploration(fact, revision, question, audit) do
    with :ok <- reviewable(fact, revision, revision.base_revision_id) do
      exploration = Repo.insert!(%FactExploration{fact_id: fact.id, revision_id: revision.id})

      version =
        version(fact, revision)
        |> Map.merge(%{"exploration_request_id" => exploration.id, "question" => question})

      with :ok <- Change.record(:fact, fact.id, "exploration_requested", version, audit) do
        {:ok, version}
      end
    end
  end

  @doc "Trusted adapter entry point. A late result is returned to the adapter as a conflict, with no write."
  def complete_exploration(attrs, audit) do
    fields = [exploration_request_id: :id, evidence: {:nonblank, 65_536}]

    with {:ok, attrs} <- Input.parse(attrs, fields),
         %FactExploration{} = exploration <-
           Repo.get(FactExploration, attrs.exploration_request_id) do
      request_target(
        exploration.fact_id,
        exploration.revision_id,
        "fact_exploration_complete",
        exploration.id,
        attrs,
        fn fact, revision ->
          complete_exploration(fact, revision, attrs, audit)
        end
      )
      |> unwrap_write_error()
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp complete_exploration(fact, revision, attrs, audit) do
    with :ok <- exploration_target(fact, revision) do
      content = snapshot(%{revision | evidence: Web.normalize(attrs.evidence)})
      extra = %{"exploration_request_id" => attrs.exploration_request_id}
      propose_snapshot(fact, revision, content, audit, extra)
    end
  end

  defp exploration_target(%Fact{current_revision_id: id, pending_revision_id: nil} = fact, %{
         id: id,
         status: :confirmed
       }),
       do: active(fact)

  defp exploration_target(fact, revision),
    do: reviewable(fact, revision, revision.base_revision_id)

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

  defp archive_fact(%{archived_at: nil} = fact, now, audit) do
    fact =
      update_fact(fact,
        pending_revision_id: nil,
        archived_at: now,
        archived_by: audit[:actor_id],
        archived_via: audit
      )

    version = pointers(fact) |> Map.put("revision_id", fact.current_revision_id)

    with :ok <- Change.record(:fact, fact.id, "archived", version, audit),
         do: {:ok, archive_view(fact)}
  end

  defp archive_fact(fact, _now, _audit), do: {:ok, archive_view(fact)}
  defp archive_view(fact), do: Map.take(fact, [:id, :archived_at, :archived_by, :archived_via])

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

  defp update_fact(fact, changes), do: fact |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp request_target(id, revision_id, name, key, input, operation) do
    transact_target(id, revision_id, fn fact, revision ->
      Request.run(name, fact.id, key, input, fn -> operation.(fact, revision) end)
    end)
  end

  defp transact_target(id, revision_id, operation) do
    Repo.transact(fn ->
      with {:ok, fact} <- lock_fact(id),
           {:ok, revision} <- find_revision(fact, revision_id),
           do: operation.(fact, revision)
    end)
  end

  defp find_revision(fact, id) do
    case Repo.get_by(FactRevision, fact_id: fact.id, id: id) do
      nil -> {:error, :not_found}
      revision -> {:ok, revision}
    end
  end

  defp lock_fact(id) do
    case Repo.one(from f in Fact, where: f.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      fact -> {:ok, fact}
    end
  end

  defp active(%{archived_at: nil}), do: :ok
  defp active(_fact), do: {:error, :fact_archived}

  defp check_current(%{current_revision_id: current}, current), do: :ok
  defp check_current(fact, _expected), do: conflict(fact, nil)

  defp reviewable(fact, revision, expected) do
    with :ok <- active(fact) do
      if revision.status == :pending and revision.id == fact.pending_revision_id and
           revision.base_revision_id == fact.current_revision_id and
           expected == fact.current_revision_id do
        :ok
      else
        conflict(fact, revision)
      end
    end
  end

  defp unwrap_write_error({:error, {:fact_revision_conflict, _details}} = conflict), do: conflict
  defp unwrap_write_error(result), do: Guard.unwrap_error(result)

  defp conflict(fact, revision) do
    details = %{
      current_revision_id: fact.current_revision_id,
      pending_revision_id: fact.pending_revision_id,
      revision_id: revision && revision.id,
      classification: revision && FactReads.classify(fact, revision)
    }

    {:error, {:fact_revision_conflict, details}}
  end

  defp version(fact, revision) do
    pointers(fact)
    |> Map.merge(%{"revision_id" => revision.id, "base_revision_id" => revision.base_revision_id})
  end

  defp pointers(fact) do
    %{
      "fact_id" => fact.id,
      "current_revision_id" => fact.current_revision_id,
      "pending_revision_id" => fact.pending_revision_id
    }
  end
end
