defmodule RintoPMO.Knowledge.RevisionWrites do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{
    Change,
    Content,
    Fact,
    FactEmbedding,
    FactExploration,
    FactIndex,
    FactReads,
    FactRevision,
    Input,
    Request,
    Skills
  }

  alias RintoPMO.References.{Guard, Web}

  @library_scope "library"
  @snapshot [:subject, :applies_to, :statement, :evidence]
  @review_target [id: :id, revision_id: :id]
  @request_id {:nonblank, 128}
  @evidence {:nullable, {:text, 65_536}}
  @cutover_constraints ~w(facts_new_content_is_dedicated fact_revisions_new_content_is_dedicated)
  @content [subject: {:nonblank, 512}, statement: {:nonblank, 8_192}]
  @optional_content [applies_to: {:nullable, {:text, 1_024}}, evidence: @evidence]

  def register(type, attrs, audit) do
    {required, optional} = content_fields(type)
    fields = required ++ optional ++ [request_id: @request_id]

    with {:ok, %{request_id: request_id} = attrs} <-
           Input.parse(attrs, present(attrs, fields, optional)) do
      input = registration_snapshot(type, attrs)

      legacy_transaction(fn -> register_request(type, request_id, input, audit) end)
      |> unwrap_write_error()
    end
  end

  defp register_request(type, request_id, input, audit) do
    with {:ok, actor_id} <- Change.creator(audit) do
      Request.run("#{type}_register", @library_scope, request_id, input, fn ->
        create_registration(type, actor_id, input, audit)
      end)
    end
  end

  defp create_registration(type, actor_id, input, audit) do
    with {:ok, fact, revision} <- create(type, actor_id, normalize(input), audit) do
      {:ok, %{resource_key(type) => fact.id, "pending_revision_id" => revision.id}}
    end
  end

  def register_habit_body(%{request_id: request_id} = attrs, audit) do
    input = Map.delete(attrs, :request_id)

    legacy_transaction(fn -> body_registration_request(request_id, input, audit) end)
    |> unwrap_write_error()
  end

  defp body_registration_request(request_id, input, audit) do
    with {:ok, actor_id} <- Change.creator(audit) do
      Request.run("habit_register", "management", request_id, input, fn ->
        create_body_registration(actor_id, input, audit)
      end)
    end
  end

  defp create_body_registration(actor_id, input, audit) do
    snapshot = registration_snapshot(:habit, %{statement: input.body})
    registration = Map.put(audit, :source, input.source)

    with {:ok, fact, _revision} <-
           create(:habit, actor_id, normalize(snapshot), audit, registration, input.reference) do
      {:ok,
       %{"habit_id" => fact.id, "confirmed" => false, "archived" => false, "content_seq" => 1}}
    end
  end

  defp create(type, actor_id, input, audit, registration \\ nil, reference \\ nil) do
    fact =
      Repo.insert!(%Fact{
        type: type,
        actor_id: actor_id,
        registered_at: DateTime.utc_now(),
        registered_via: registration || audit,
        habit_reference: reference
      })

    with {:ok, revision} <- submit(fact, %{}, input, "created", audit) do
      {:ok, fact, revision}
    end
  end

  def propose(type, attrs, audit) do
    required = [id: :id, base_revision_id: {:nullable, :id}, request_id: @request_id]

    with {:ok, %{id: id, request_id: request_id} = attrs} <-
           Input.parse(attrs, required ++ correction_fields(type, attrs)) do
      input = Map.drop(attrs, [:id, :request_id])

      legacy_transaction(fn -> propose_request(type, id, request_id, input, audit) end)
      |> unwrap_write_error()
    end
  end

  # Without a confirmed snapshot, resubmission requires the type's mandatory
  # content; the rejected revision is not a source of content.
  defp correction_fields(type, %{base_revision_id: nil} = attrs) do
    {required, optional} = content_fields(type)
    required ++ present(attrs, optional, optional)
  end

  defp correction_fields(type, attrs) do
    {required, optional} = content_fields(type)
    content = required ++ optional
    present(attrs, content, content)
  end

  defp content_fields(:fact), do: {@content, @optional_content}

  defp content_fields(:habit) do
    {Keyword.take(@content, [:statement]),
     Keyword.take(@content, [:subject]) ++ @optional_content}
  end

  defp propose_request(type, id, request_id, input, audit) do
    with {:ok, fact} <- lock_record(type, id) do
      Request.run(
        "#{type}_propose_correction",
        @library_scope <> "/" <> id,
        request_id,
        input,
        fn ->
          propose_current(fact, input, audit)
        end
      )
    end
  end

  defp propose_current(%{content_source: :dedicated}, _, _),
    do:
      {:error,
       {:validation_error,
        %{markdown: ["use the complete manuscript and both revision pointers"]}}}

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
      {:ok, nil, fact.type |> registration_snapshot(input) |> normalize()}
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
    case stage_snapshot(fact, base, content, "corrected", audit, event_extra) do
      {:ok, revision, :unchanged} -> unchanged(revision)
      {:ok, revision, :submitted} -> {:ok, %{"revision_id" => revision.id}}
      error -> error
    end
  end

  defp stage_snapshot(fact, base, content, action, audit, event_extra \\ %{}) do
    pending = fact.pending_revision_id && Repo.get!(FactRevision, fact.pending_revision_id)

    cond do
      not is_nil(base) and content == snapshot(base) ->
        {:ok, base, :unchanged}

      pending && content == snapshot(pending) ->
        {:ok, pending, :unchanged}

      true ->
        with {:ok, revision} <- submit(fact, base || %{}, content, action, audit, event_extra),
             do: {:ok, revision, :submitted}
    end
  end

  defp unchanged(revision), do: {:ok, %{"revision_id" => revision.id, "status" => "unchanged"}}

  defp snapshot(attrs),
    do: Map.merge(%{applies_to: nil, evidence: nil}, Map.take(attrs, @snapshot))

  defp registration_snapshot(:habit, attrs), do: snapshot(Map.put_new(attrs, :subject, ""))
  defp registration_snapshot(:fact, attrs), do: snapshot(attrs)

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
    seq = if fact.type == :habit, do: (fact.habit_content_seq || 0) + 1

    revision =
      Repo.insert!(
        struct!(
          FactRevision,
          Map.merge(input, %{
            fact_id: fact.id,
            habit_content_seq: seq,
            base_revision_id: fact.current_revision_id,
            proposed_at: DateTime.utc_now(),
            proposed_via: audit
          })
        )
      )

    fact = update_fact(fact, pending_revision_id: revision.id, habit_content_seq: seq)
    version = version(fact, revision) |> Map.merge(event_extra)

    confirmation = %{
      "revision_id" => revision.id,
      "expected_current_revision_id" => revision.base_revision_id
    }

    with {:ok, _job} <- FactEmbedding.enqueue(revision.id),
         :ok <-
           Change.record(fact.type, fact.id, action, version, audit, approval(confirmation, seq)) do
      {:ok, revision}
    end
  end

  defp approval(payload, nil), do: payload
  defp approval(payload, seq), do: Map.put(payload, "expected_content_seq", seq)

  def confirm(type, attrs, audit), do: original_review(type, :confirm, attrs, audit)
  def reject(type, attrs, audit), do: original_review(type, :reject, attrs, audit)

  defp original_review(type, action, attrs, audit) do
    with {:ok, result} <- decide_revision(type, action, attrs, audit),
         do: {:ok, Map.delete(result, :replayed)}
  end

  @doc false
  def decide_revision(type, :confirm, attrs, audit) do
    with {:ok, attrs} <-
           Input.parse(attrs, @review_target ++ [expected_current_revision_id: {:nullable, :id}]) do
      review(type, attrs, :confirmed, audit)
    end
  end

  def decide_revision(type, :reject, attrs, audit) do
    with {:ok, attrs} <- Input.parse(attrs, @review_target),
         do: review(type, attrs, :rejected, audit)
  end

  defp review(type, attrs, status, audit) do
    transact_target(type, attrs.id, attrs.revision_id, fn fact, revision ->
      expected = Map.get(attrs, :expected_current_revision_id, revision.base_revision_id)
      review_decision(fact, revision, expected, status, audit)
    end)
  end

  defp review_decision(fact, revision, expected, status, audit) do
    with {:ok, _} <- Content.resolve(Repo, fact, revision) do
      if revision.status == status and expected == revision.base_revision_id do
        {:ok, review_result(fact, revision, true)}
      else
        decide(fact, revision, expected, status, audit)
      end
    end
  end

  def edit_habit_body(%{id: id, expected_content_seq: seq, body: body}, audit) do
    legacy_transaction(fn -> edit_locked_habit_body(id, seq, body, audit) end)
    |> unwrap_write_error()
  end

  defp edit_locked_habit_body(id, seq, body, audit) do
    with {:ok, fact, latest} <- lock_habit_sequence(id, seq),
         :ok <- active(fact),
         {:ok, base, content} <- body_edit_snapshot(fact, latest, body),
         {:ok, revision, _outcome} <- stage_snapshot(fact, base, content, "edited", audit) do
      {:ok, {fact, revision}}
    end
  end

  # The sequence checks the latest submission; it does not select the base.
  # The existing hidden tool can still edit a live first draft in place as a
  # new candidate. A rejected first draft is never a source of inherited fields.
  defp body_edit_snapshot(%{content_source: :dedicated}, _, _),
    do:
      {:error,
       {:validation_error,
        %{markdown: ["use the complete manuscript and both revision pointers"]}}}

  defp body_edit_snapshot(
         %{current_revision_id: nil, pending_revision_id: id},
         %{id: id, status: :pending} = draft,
         body
       ) do
    {:ok, draft, snapshot(%{draft | statement: Web.normalize(body)})}
  end

  defp body_edit_snapshot(fact, _latest, body) do
    correction_snapshot(fact, %{base_revision_id: fact.current_revision_id, statement: body})
  end

  def confirm_habit_sequence(%{id: id, expected_content_seq: seq}, audit) do
    Repo.transact(fn ->
      with {:ok, fact, latest} <- lock_habit_sequence(id, seq),
           {:ok, result} <-
             review_decision(fact, latest, latest.base_revision_id, :confirmed, audit) do
        {:ok, result |> Map.delete(:replayed) |> Map.put(:archived, not is_nil(fact.archived_at))}
      end
    end)
  end

  defp lock_habit_sequence(id, seq) do
    case lock_record(:habit, id) do
      {:ok, %{habit_content_seq: ^seq} = habit} ->
        revision = Repo.get_by!(FactRevision, fact_id: id, habit_content_seq: seq)
        {:ok, habit, revision}

      {:ok, %{habit_content_seq: latest}} ->
        {:error, {:knowledge_content_conflict, latest}}

      error ->
        error
    end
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
             Change.record(
               fact.type,
               fact.id,
               Atom.to_string(status),
               version(fact, revision),
               audit
             ),
           :ok <- source_confirmation(fact, revision) do
        {:ok, review_result(fact, revision, false)}
      end
    end
  end

  defp source_confirmation(%{type: :habit, id: id}, %{status: :confirmed, habit_content_seq: seq}),
       do: Skills.source_confirmed(%{id: id, content_seq: seq})

  defp source_confirmation(_fact, _revision), do: :ok

  defp review_result(fact, revision, replay) do
    status =
      if replay and revision.status == :confirmed,
        do: "already_confirmed",
        else: Atom.to_string(revision.status)

    result = %{
      result_key(fact.type) => fact.id,
      revision_id: revision.id,
      current_revision_id: fact.current_revision_id,
      pending_revision_id: fact.pending_revision_id,
      status: status,
      replayed: replay,
      reviewed_at: revision.reviewed_at,
      reviewed_by: revision.reviewed_by
    }

    result = with_sequence(result, fact.type, revision.habit_content_seq, :content_seq)

    if revision.status == :confirmed do
      Map.merge(result, %{confirmed_at: revision.reviewed_at, confirmed_by: revision.reviewed_by})
    else
      result
    end
  end

  def request_exploration(attrs, audit), do: request_exploration(:fact, attrs, audit)

  def request_exploration(type, attrs, audit) do
    with {:ok, {_outcome, result}} <- explore_revision(type, attrs, audit, nil),
         do: {:ok, result}
  end

  @doc false
  def request_card_exploration(type, attrs, audit, legacy_key),
    do: explore_revision(type, attrs, audit, legacy_key)

  defp explore_revision(type, attrs, audit, legacy_key) do
    fields = @review_target ++ [request_id: @request_id, question: {:nonblank, 8_192}]

    with {:ok, attrs} <- Input.parse(attrs, fields) do
      transact_target(type, attrs.id, attrs.revision_id, fn fact, revision ->
        request_question(fact, revision, attrs, audit, legacy_key)
      end)
    end
  end

  defp request_question(fact, revision, attrs, audit, legacy_key) do
    operation = "#{fact.type}_exploration_request"

    case legacy_exploration(fact.type, operation, attrs, legacy_key) do
      {:ok, result} ->
        {:ok, {:replayed, result}}

      :miss ->
        Request.run_with_status(operation, fact.id, attrs.request_id, attrs, fn ->
          record_exploration(fact, revision, attrs.question, audit)
        end)
    end
  end

  defp legacy_exploration(:fact, operation, attrs, key) when is_binary(key),
    do: Request.fetch_success(operation, attrs.id, key, %{attrs | request_id: key})

  defp legacy_exploration(_type, _operation, _attrs, _key), do: :miss

  defp record_exploration(fact, revision, question, audit) do
    with :ok <- reviewable(fact, revision, revision.base_revision_id) do
      request_id = exploration_id(fact, revision)

      version =
        version(fact, revision)
        |> Map.merge(%{"exploration_request_id" => request_id, "question" => question})

      with :ok <- Change.record(fact.type, fact.id, "exploration_requested", version, audit) do
        {:ok, version}
      end
    end
  end

  defp exploration_id(%{type: :fact} = fact, revision),
    do: Repo.insert!(%FactExploration{fact_id: fact.id, revision_id: revision.id}).id

  defp exploration_id(%{type: :habit}, _revision), do: Ecto.UUID.generate()

  @doc "Trusted adapter entry point. A late result is returned to the adapter as a conflict, with no write."
  def complete_exploration(attrs, audit) do
    fields = [exploration_request_id: :id, evidence: {:nonblank, 65_536}]

    with {:ok, attrs} <- Input.parse(attrs, fields),
         %FactExploration{} = exploration <-
           Repo.get(FactExploration, attrs.exploration_request_id) do
      legacy_write(fn -> complete_for_original(exploration, attrs, audit) end)
      |> unwrap_write_error()
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp complete_for_original(exploration, attrs, audit) do
    request_target(
      exploration.fact_id,
      exploration.revision_id,
      "fact_exploration_complete",
      exploration.id,
      attrs,
      fn fact, revision -> complete_exploration(fact, revision, attrs, audit) end
    )
  end

  defp complete_exploration(%{content_source: :dedicated}, _, _, _),
    do:
      {:error,
       {:validation_error, %{markdown: ["exploration cannot write evidence-only revisions"]}}}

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

  def archive(type, %{ids: ids} = attrs, audit) do
    Repo.transact(fn ->
      facts =
        Repo.all(
          from f in Fact.of_type(type), where: f.id in ^ids, order_by: f.id, lock: "FOR UPDATE"
        )

      with true <- length(facts) == length(ids),
           :ok <- verify_coverage(type, facts, attrs) do
        now = DateTime.utc_now()
        Change.map_all(facts, &archive_fact(&1, now, audit))
      else
        false -> {:error, :not_found}
        error -> error
      end
    end)
  end

  defp verify_coverage(:habit, facts, %{skill_id: id}) when not is_nil(id),
    do: Skills.verify_archive(facts, id)

  defp verify_coverage(_type, _facts, _attrs), do: :ok

  defp archive_fact(%{archived_at: nil} = fact, now, audit) do
    fact =
      update_fact(fact,
        pending_revision_id: nil,
        archived_at: now,
        archived_by: audit[:actor_id],
        archived_via: audit
      )

    version = pointers(fact) |> Map.put("revision_id", fact.current_revision_id)

    with :ok <- Change.record(fact.type, fact.id, "archived", version, audit),
         do: {:ok, archive_view(fact)}
  end

  defp archive_fact(fact, _now, _audit), do: {:ok, archive_view(fact)}
  defp archive_view(fact), do: Map.take(fact, [:id, :archived_at, :archived_by, :archived_via])

  def retry_embedding(type, %{id: id, revision_id: revision_id}) do
    Repo.transact(fn ->
      with {:ok, fact} <- lock_record(type, id),
           :ok <- active(fact),
           {:ok, revision} <- find_revision(fact, revision_id),
           :ok <- check_current(fact, revision.id) do
        {:ok, FactIndex.retry(revision)}
      end
    end)
  end

  defp update_fact(fact, changes), do: fact |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp request_target(id, revision_id, name, key, input, operation) do
    transact_target(:fact, id, revision_id, fn fact, revision ->
      Request.run(name, fact.id, key, input, fn -> operation.(fact, revision) end)
    end)
  end

  defp transact_target(type, id, revision_id, operation) do
    Repo.transact(fn ->
      with {:ok, fact} <- lock_record(type, id),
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

  defp lock_record(type, id) do
    case Repo.one(from f in Fact.of_type(type), where: f.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      fact -> {:ok, fact}
    end
  end

  defp active(%{archived_at: nil}), do: :ok
  defp active(%{type: :fact}), do: {:error, :fact_archived}
  defp active(%{type: :habit}), do: {:error, :habit_archived}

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

  defp unwrap_write_error({:error, {key, _details}} = conflict)
       when key in [:fact_revision_conflict, :habit_revision_conflict],
       do: conflict

  defp unwrap_write_error(result), do: Guard.unwrap_error(result)

  defp legacy_transaction(write), do: legacy_write(fn -> Repo.transact(write) end)

  # The database fence also catches an older binary trying to write. On the
  # current binary return an actionable refusal after the entire transaction rolls back.
  defp legacy_write(write) do
    write.()
  rescue
    error in Ecto.ConstraintError ->
      if error.constraint in @cutover_constraints,
        do: {:error, :legacy_content_not_connected},
        else: reraise(error, __STACKTRACE__)
  end

  defp conflict(fact, revision) do
    details = %{
      current_revision_id: fact.current_revision_id,
      pending_revision_id: fact.pending_revision_id,
      revision_id: revision && revision.id,
      classification: revision && FactReads.classify(fact, revision)
    }

    {:error, {conflict_key(fact.type), details}}
  end

  defp version(fact, revision) do
    pointers(fact)
    |> Map.merge(%{"revision_id" => revision.id, "base_revision_id" => revision.base_revision_id})
    |> with_sequence(fact.type, revision.habit_content_seq, "content_seq")
  end

  defp pointers(fact) do
    %{
      resource_key(fact.type) => fact.id,
      "current_revision_id" => fact.current_revision_id,
      "pending_revision_id" => fact.pending_revision_id
    }
  end

  defp with_sequence(payload, :fact, _seq, _key), do: payload
  defp with_sequence(payload, :habit, seq, key), do: Map.put(payload, key, seq)

  defp resource_key(:fact), do: "fact_id"
  defp resource_key(:habit), do: "habit_id"
  defp result_key(:fact), do: :fact_id
  defp result_key(:habit), do: :habit_id
  defp conflict_key(:fact), do: :fact_revision_conflict
  defp conflict_key(:habit), do: :habit_revision_conflict
end
