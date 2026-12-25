defmodule RintoPMO.LegacyKnowledgeFixture do
  @moduledoc false

  import Ecto.Query

  alias Ecto.Changeset
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.ContentBlocks

  alias RintoPMO.Knowledge.{
    Change,
    Content,
    Fact,
    FactExploration,
    FactReads,
    FactRevision,
    Facts,
    HabitManagement,
    Habits,
    Input,
    Request
  }

  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Repo

  @library_scope "library"
  @request_id {:nonblank, 128}
  @evidence {:nullable, {:text, 65_536}}
  @content [subject: {:nonblank, 512}, statement: {:nonblank, 8_192}]
  @optional_content [applies_to: {:nullable, {:text, 1_024}}, evidence: @evidence]

  def register(Facts, attrs, audit), do: register_typed(:fact, attrs, audit)
  def register(Habits, attrs, audit), do: register_typed(:habit, attrs, audit)
  def register(HabitManagement, attrs, audit), do: register_habit_body(attrs, audit)

  def propose(Facts, attrs, audit), do: propose_typed(:fact, attrs, audit)
  def propose(Habits, attrs, audit), do: propose_typed(:habit, attrs, audit)

  def update(HabitManagement, attrs, audit), do: edit_habit_body(attrs, audit)

  def complete_exploration(Facts, attrs, audit), do: do_complete_exploration(attrs, audit)

  def import_snapshot(operation), do: operation.()

  defp register_typed(type, attrs, audit) do
    {required, optional} = content_fields(type)
    fields = required ++ optional ++ [request_id: @request_id]

    with {:ok, %{request_id: request_id} = parsed} <-
           Input.parse(attrs, present(attrs, fields, optional)) do
      input = registration_snapshot(type, parsed)
      run_tx(fn repo -> do_register_typed(repo, type, request_id, input, audit) end)
    end
  end

  defp do_register_typed(repo, type, request_id, input, audit) do
    with {:ok, auth} <- actor_auth(repo, audit) do
      Request.run("#{type}_register", @library_scope, request_id, input, fn ->
        create_dedicated(repo, type, auth, normalize(input), audit)
      end)
    end
  end

  defp register_habit_body(attrs, audit) do
    fields = [
      body: {:nonblank, 8_192},
      source: {:default, {:nullable, {:text, 255}}, "manual"},
      reference: {:default, {:nullable, {:text, 512}}, nil},
      request_id: @request_id
    ]

    with {:ok, %{request_id: request_id} = parsed} <- Input.parse(attrs, fields) do
      input = Map.delete(parsed, :request_id)
      run_tx(fn repo -> do_register_habit_body(repo, request_id, input, audit) end)
    end
  end

  defp do_register_habit_body(repo, request_id, input, audit) do
    with {:ok, auth} <- actor_auth(repo, audit) do
      Request.run("habit_register", "management", request_id, input, fn ->
        insert_habit_body(repo, auth, input, audit)
      end)
    end
  end

  defp insert_habit_body(repo, auth, input, audit) do
    snapshot = registration_snapshot(:habit, %{statement: input.body})
    registration = Map.put(audit, :source, input.source)

    with {:ok, fact, _rev} <-
           insert_dedicated_record(
             repo,
             :habit,
             auth,
             normalize(snapshot),
             audit,
             registration,
             input.reference
           ) do
      {:ok,
       %{
         "habit_id" => fact.id,
         "confirmed" => false,
         "archived" => false,
         "content_seq" => 1
       }}
    end
  end

  defp create_dedicated(repo, type, auth, input, audit) do
    with {:ok, fact, revision} <- insert_dedicated_record(repo, type, auth, input, audit) do
      {:ok, %{resource_key(type) => fact.id, "pending_revision_id" => revision.id}}
    end
  end

  defp insert_dedicated_record(
         repo,
         type,
         auth,
         input,
         audit,
         registration \\ nil,
         reference \\ nil
       ) do
    title = input.subject || ""
    markdown = compose_markdown(input)

    with {:ok, source} <- prepare_source(title, markdown),
         {:ok, doc} <- Content.dedicated_document(repo),
         {:ok, fact} <-
           repo.insert(%Fact{
             type: type,
             content_source: :dedicated,
             document_id: doc.id,
             actor_id: auth.actor_id,
             registered_at: DateTime.utc_now(),
             registered_via: registration || audit,
             habit_reference: reference
           }),
         {:ok, revision} <-
           persist_dedicated_revision(repo, auth, fact, nil, source, "created", audit, %{}) do
      {:ok, fact, revision}
    end
  end

  defp propose_typed(type, attrs, audit) do
    required = [id: :id, base_revision_id: {:nullable, :id}, request_id: @request_id]

    with {:ok, %{id: id, request_id: request_id} = parsed} <-
           Input.parse(attrs, required ++ correction_fields(type, attrs)) do
      input = Map.drop(parsed, [:id, :request_id])
      run_tx(fn repo -> do_propose_typed(repo, type, id, request_id, input, audit) end)
    end
  end

  defp do_propose_typed(repo, type, id, request_id, input, audit) do
    with {:ok, fact} <- lock_record(repo, type, id),
         {:ok, auth} <- any_actor_auth(repo, audit, fact.actor_id) do
      Request.run(
        "#{type}_propose_correction",
        @library_scope <> "/" <> id,
        request_id,
        input,
        fn -> propose_current(repo, auth, fact, input, audit) end
      )
    end
  end

  defp propose_current(repo, auth, fact, input, audit) do
    with :ok <- active(fact),
         :ok <- check_current(fact, input.base_revision_id),
         {:ok, base_snap, title, markdown} <- correction_content(repo, fact, input) do
      propose_dedicated(repo, auth, fact, base_snap, title, markdown, audit, %{})
    end
  end

  defp correction_content(repo, fact, %{base_revision_id: nil} = input) do
    rejected =
      from r in FactRevision,
        where: r.fact_id == ^fact.id and is_nil(r.base_revision_id) and r.status == :rejected

    if repo.exists?(rejected) do
      norm = fact.type |> registration_snapshot(input) |> normalize()
      {:ok, nil, norm.subject || "", compose_markdown(norm)}
    else
      conflict(fact, nil)
    end
  end

  defp correction_content(repo, fact, %{base_revision_id: id} = input) do
    with {:ok, base_snap} <- Content.fetch(repo, fact, id) do
      norm = normalize(input)
      title = Map.get(norm, :subject, base_snap.title) || ""
      markdown = merge_markdown(base_snap.markdown, norm)
      {:ok, base_snap, title, markdown}
    end
  end

  defp propose_dedicated(repo, auth, fact, base_snap, title, markdown, audit, event_extra) do
    pending_snap = fetch_pending_snapshot(repo, fact)

    cond do
      not is_nil(base_snap) and {base_snap.title, base_snap.markdown} == {title, markdown} ->
        {:ok, %{"revision_id" => base_snap.revision.id, "status" => "unchanged"}}

      not is_nil(pending_snap) and
          {pending_snap.title, pending_snap.markdown} == {title, markdown} ->
        {:ok, %{"revision_id" => pending_snap.revision.id, "status" => "unchanged"}}

      true ->
        submit_dedicated(repo, auth, fact, base_snap, title, markdown, audit, event_extra)
    end
  end

  defp fetch_pending_snapshot(_repo, %{pending_revision_id: nil}), do: nil

  defp fetch_pending_snapshot(repo, %{pending_revision_id: pid} = fact) do
    {:ok, snap} = Content.fetch(repo, fact, pid)
    snap
  end

  defp submit_dedicated(repo, auth, fact, base_snap, title, markdown, audit, event_extra) do
    with {:ok, source} <- prepare_source(title, markdown),
         {:ok, revision} <-
           persist_dedicated_revision(
             repo,
             auth,
             fact,
             base_snap,
             source,
             "corrected",
             audit,
             event_extra
           ) do
      {:ok, %{"revision_id" => revision.id}}
    end
  end

  defp edit_habit_body(attrs, audit) do
    fields = [
      id: :id,
      body: {:nonblank, 8_192},
      expected_content_seq: {:integer, 1..1_000_000}
    ]

    with {:ok, parsed} <- Input.parse(attrs, fields) do
      body = Web.normalize(parsed.body)
      run_tx(fn repo -> do_edit_habit_body(repo, parsed, body, audit) end)
    end
  end

  defp do_edit_habit_body(repo, parsed, body, audit) do
    with {:ok, habit} <- lock_record(repo, :habit, parsed.id),
         {:ok, auth} <- any_actor_auth(repo, audit, habit.actor_id),
         :ok <- active(habit),
         :ok <- check_seq(habit, parsed.expected_content_seq),
         {:ok, latest_snap} <- latest_habit_snapshot(repo, habit) do
      apply_habit_body_edit(repo, auth, habit, latest_snap, body, audit)
    end
  end

  defp apply_habit_body_edit(_repo, _auth, habit, %{markdown: body} = snap, body, _audit) do
    {:ok, habit_view(habit, snap.revision, body)}
  end

  defp apply_habit_body_edit(repo, auth, habit, latest_snap, body, audit) do
    with {:ok, source} <- prepare_source(latest_snap.title, body),
         {:ok, revision} <-
           persist_dedicated_revision(
             repo,
             auth,
             habit,
             latest_snap,
             source,
             "corrected",
             audit,
             %{}
           ) do
      updated = repo.get!(Fact, habit.id)
      {:ok, habit_view(updated, revision, body)}
    end
  end

  defp do_complete_exploration(attrs, audit) do
    fields = [exploration_request_id: :id, evidence: {:nonblank, 65_536}]

    with {:ok, parsed} <- Input.parse(attrs, fields),
         %FactExploration{} = exploration <-
           Repo.get(FactExploration, parsed.exploration_request_id) do
      run_tx(fn repo -> run_exploration_completion(repo, exploration, parsed, audit) end)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp run_exploration_completion(repo, exploration, parsed, audit) do
    with {:ok, fact} <- lock_record(repo, :fact, exploration.fact_id),
         {:ok, auth} <- any_actor_auth(repo, audit, fact.actor_id) do
      Request.run(
        "fact_exploration_complete",
        @library_scope <> "/" <> fact.id,
        exploration.id,
        parsed,
        fn -> finish_exploration_write(repo, auth, fact, exploration, parsed, audit) end
      )
    end
  end

  defp finish_exploration_write(repo, auth, fact, exploration, parsed, audit) do
    with {:ok, rev_snap} <- Content.fetch(repo, fact, exploration.revision_id),
         :ok <- exploration_target(fact, rev_snap.revision) do
      evidence = Web.normalize(parsed.evidence)
      markdown = rev_snap.markdown <> "\n\n" <> evidence
      extra = %{"exploration_request_id" => parsed.exploration_request_id}
      propose_dedicated(repo, auth, fact, rev_snap, rev_snap.title, markdown, audit, extra)
    end
  end

  defp run_tx(fun) do
    case Repo.transact(fun) do
      {:error, {code, _details}} = err
      when code in [:fact_revision_conflict, :habit_revision_conflict] ->
        err

      other ->
        Guard.unwrap_error(other)
    end
  end

  defp persist_dedicated_revision(repo, auth, fact, base_snap, source, action, audit, event_extra) do
    event = if action == "created", do: :create, else: :direct
    seq = if fact.type == :habit, do: (fact.habit_content_seq || 0) + 1

    with {:ok, version} <- Content.append(repo, auth, fact, base_snap, source, event),
         {:ok, revision} <-
           repo.insert(%FactRevision{
             fact_id: fact.id,
             content_document_id: fact.document_id,
             document_revision_id: version.id,
             habit_content_seq: seq,
             base_revision_id: fact.current_revision_id,
             proposed_at: DateTime.utc_now(),
             proposed_via: audit
           }),
         {:ok, updated} <-
           repo.update(
             Changeset.change(fact,
               pending_revision_id: revision.id,
               habit_content_seq: seq
             )
           ),
         :ok <- record_change(updated, revision, action, audit, event_extra) do
      {:ok, revision}
    end
  end

  defp record_change(fact, revision, action, audit, event_extra) do
    subject =
      %{
        resource_key(fact.type) => fact.id,
        "revision_id" => revision.id,
        "base_revision_id" => revision.base_revision_id,
        "current_revision_id" => fact.current_revision_id,
        "pending_revision_id" => revision.id
      }
      |> maybe_put_seq(fact.type, revision.habit_content_seq)
      |> Map.merge(event_extra)

    confirmation =
      %{
        "revision_id" => revision.id,
        "expected_current_revision_id" => revision.base_revision_id
      }
      |> maybe_put_expected_seq(fact.type, revision.habit_content_seq)

    Change.record(fact.type, fact.id, action, subject, audit, confirmation)
  end

  defp maybe_put_seq(map, :habit, seq), do: Map.put(map, "content_seq", seq)
  defp maybe_put_seq(map, :fact, _seq), do: map

  defp maybe_put_expected_seq(map, :habit, seq), do: Map.put(map, "expected_content_seq", seq)
  defp maybe_put_expected_seq(map, :fact, _seq), do: map

  defp prepare_source(title, markdown) do
    case ContentBlocks.source(title, markdown) do
      {:ok, source} -> {:ok, source}
      {:error, code, details} -> {:error, {code, details}}
    end
  end

  defp compose_markdown(input) do
    [input[:statement], input[:applies_to], input[:evidence]]
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.join("\n\n")
  end

  defp merge_markdown(base_markdown, norm) do
    case Map.get(norm, :statement) do
      nil ->
        extra =
          [norm[:applies_to], norm[:evidence]]
          |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))

        if extra == [], do: base_markdown, else: Enum.join([base_markdown | extra], "\n\n")

      _ ->
        compose_markdown(norm)
    end
  end

  defp actor_auth(repo, audit) do
    with {:ok, actor_id} <- Change.creator(audit),
         %Actor{} = actor <- repo.get(Actor, actor_id) do
      {:ok, %{actor: actor, actor_id: actor.id, keys: :web}}
    else
      nil -> {:error, {:validation_error, %{actor_id: ["does not exist"]}}}
      error -> error
    end
  end

  defp any_actor_auth(repo, audit, fallback_actor_id) do
    actor_id = Map.get(audit, :actor_id) || Map.get(audit, "actor_id") || fallback_actor_id

    case (actor_id && repo.get(Actor, actor_id)) || repo.get(Actor, fallback_actor_id) do
      %Actor{} = actor -> {:ok, %{actor: actor, actor_id: actor.id, keys: :web}}
      _ -> {:error, {:validation_error, %{actor_id: ["does not exist"]}}}
    end
  end

  defp lock_record(repo, type, id) do
    case repo.one(from f in Fact.of_type(type), where: f.id == ^id, lock: "FOR UPDATE") do
      %Fact{} = fact -> {:ok, fact}
      nil -> {:error, :not_found}
    end
  end

  defp active(%Fact{archived_at: nil}), do: :ok
  defp active(%Fact{type: :fact}), do: {:error, :fact_archived}
  defp active(%Fact{type: :habit}), do: {:error, :habit_archived}

  defp check_current(%Fact{current_revision_id: id}, id), do: :ok
  defp check_current(fact, expected), do: conflict(fact, expected)

  defp check_seq(%Fact{habit_content_seq: seq}, seq), do: :ok

  defp check_seq(%Fact{id: id, habit_content_seq: current}, expected),
    do:
      {:error,
       {:habit_revision_conflict,
        %{habit_id: id, expected_content_seq: expected, actual: current}}}

  defp latest_habit_snapshot(repo, habit) do
    rev =
      repo.one!(
        from r in FactRevision,
          where: r.fact_id == ^habit.id and r.habit_content_seq == ^habit.habit_content_seq
      )

    Content.fetch(repo, habit, rev.id)
  end

  defp habit_view(habit, revision, body) do
    confirmed = revision.status == :confirmed

    habit
    |> Map.take([
      :id,
      :actor_id,
      :registered_at,
      :registered_via,
      :archived_at,
      :archived_by,
      :archived_via
    ])
    |> Map.merge(%{
      reference: habit.habit_reference,
      archived: not is_nil(habit.archived_at),
      body: body,
      content_seq: revision.habit_content_seq,
      confirmed: confirmed,
      confirmed_at: if(confirmed, do: revision.reviewed_at),
      confirmed_by: if(confirmed, do: revision.reviewed_by)
    })
  end

  defp exploration_target(%Fact{current_revision_id: id, pending_revision_id: nil} = fact, %{
         id: id,
         status: :confirmed
       }),
       do: active(fact)

  defp exploration_target(%Fact{pending_revision_id: id} = fact, %{id: id, status: :pending}),
    do: active(fact)

  defp exploration_target(fact, revision),
    do: conflict(fact, revision.id, FactReads.classify(fact, revision))

  defp conflict(fact, expected, classification \\ nil) do
    code = if fact.type == :fact, do: :fact_revision_conflict, else: :habit_revision_conflict

    details = %{
      current_revision_id: fact.current_revision_id,
      pending_revision_id: fact.pending_revision_id,
      expected: expected
    }

    details =
      if classification, do: Map.put(details, :classification, classification), else: details

    {:error, {code, details}}
  end

  defp content_fields(:fact), do: {@content, @optional_content}

  defp content_fields(:habit) do
    {Keyword.take(@content, [:statement]),
     Keyword.take(@content, [:subject]) ++ @optional_content}
  end

  defp correction_fields(type, %{base_revision_id: nil} = attrs) do
    {required, optional} = content_fields(type)
    required ++ present(attrs, optional, optional)
  end

  defp correction_fields(type, attrs) do
    {required, optional} = content_fields(type)
    content = required ++ optional
    present(attrs, content, content)
  end

  defp registration_snapshot(:habit, attrs), do: snapshot(Map.put_new(attrs, :subject, ""))
  defp registration_snapshot(:fact, attrs), do: snapshot(attrs)

  defp snapshot(attrs),
    do:
      Map.merge(
        %{applies_to: nil, evidence: nil},
        Map.take(attrs, [:subject, :applies_to, :statement, :evidence])
      )

  defp normalize(attrs),
    do: Web.normalize_fields(attrs, [:subject, :applies_to, :statement, :evidence])

  defp present(attrs, fields, optional) do
    Enum.reject(fields, fn {key, _} ->
      Keyword.has_key?(optional, key) and not Map.has_key?(attrs, key) and
        not Map.has_key?(attrs, Atom.to_string(key))
    end)
  end

  defp resource_key(:fact), do: "fact_id"
  defp resource_key(:habit), do: "habit_id"
end
