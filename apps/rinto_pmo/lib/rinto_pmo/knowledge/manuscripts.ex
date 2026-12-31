defmodule RintoPMO.Knowledge.Manuscripts do
  @moduledoc false

  import Ecto.Query
  alias Ecto.Changeset
  alias RintoPMO.Documents.{ContentBlocks, Document}
  alias RintoPMO.Knowledge.{Change, Content, Fact, FactRevision, Input, Request}
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.Authority

  @text [title: {:text, 512}, markdown: {:nonblank, 65_536}, request_id: {:nonblank, 128}]
  @proposal [base_revision_id: {:nullable, :id}, expected_pending_revision_id: {:nullable, :id}] ++
              @text

  def register(caller, type, params) do
    Authority.write(caller, "tool:#{type}-register", fn repo, auth ->
      register_authorized(repo, auth, caller, type, params)
    end)
    |> Guard.unwrap_error()
  end

  defp register_authorized(repo, auth, caller, type, params) do
    with %{source: :multica} <- auth.actor,
         :ok <- agent_caller(caller),
         {:ok, input} <- parse(params, @text),
         {:ok, canonical, source} <- prepare(input) do
      audit = %{actor_id: auth.actor_id, channel: "mcp"}

      request(
        "#{type}_register",
        "library",
        input.request_id,
        auth,
        canonical,
        fn -> create(repo, auth, type, audit, source) end,
        fn _ -> true end,
        &backfill_registered_content_document_id(repo, type, &1)
      )
    else
      %{source: _} -> {:error, :knowledge_agent_required}
      error -> error
    end
  end

  def propose(caller, type, id, params) do
    Authority.write(caller, action(type), fn repo, auth ->
      propose_authorized(repo, auth, {type, id}, params, channel(caller))
    end)
    |> Guard.unwrap_error()
  end

  defp propose_authorized(repo, auth, {type, id}, params, channel) do
    with {:ok, record} <- find(repo, type, id, :locked),
         :ok <- Content.grant(auth, type),
         {:ok, input} <- parse(params, @proposal),
         {:ok, canonical, source} <- prepare(input) do
      fingerprint =
        Map.merge(Map.take(input, [:base_revision_id, :expected_pending_revision_id]), canonical)

      request(
        "#{type}_propose_correction",
        {:library_record, record.id},
        input.request_id,
        auth,
        fingerprint,
        fn -> write_proposal(repo, auth, record, input, source, canonical, channel) end,
        &(Content.grant(&1, type) == :ok),
        &maybe_backfill_content_document_id(&1, record.document_id)
      )
    end
  end

  def preview(caller, type, id, params) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, action(type)),
         :ok <- Content.grant(auth, type),
         {:ok, input} <- parse(params, @proposal),
         {:ok, canonical, _} <- prepare(input),
         {:ok, result} <- preview_snapshot(type, id, input, canonical),
         {:ok, latest} <- Authority.read(caller),
         :ok <- Authority.need(latest, action(type)),
         :ok <- Content.grant(latest, type) do
      {:ok, result}
    end
  end

  defp preview_snapshot(type, id, input, canonical) do
    Repo.transact(fn repo ->
      with {:ok, record} <- find(repo, type, id, :shared),
           {:ok, {base, pending}} <- targets(repo, record, input) do
        view = %{
          type: type,
          id: id,
          base_revision_id: record.current_revision_id,
          expected_pending_revision_id: record.pending_revision_id,
          canonical: canonical,
          from_current: side(base, canonical),
          from_pending: side(pending, canonical)
        }

        {:ok, put_sequence(view, type, record.habit_content_seq)}
      end
    end)
  end

  defp parse(%{} = external, fields) do
    keys = Map.new(fields, fn {key, _} -> {Atom.to_string(key), key} end)
    params = Map.new(external, fn {key, val} -> {Map.get(keys, key, key), val} end)

    case Input.parse(params, fields) do
      {:error, reason, details} -> {:error, {reason, details}}
      answer -> answer
    end
  end

  defp prepare(input) do
    canonical = %{title: input.title, markdown: Web.normalize(input.markdown)}

    case ContentBlocks.source(canonical.title, canonical.markdown) do
      {:ok, source} -> {:ok, canonical, source}
      {:error, reason, details} -> {:error, {reason, details}}
      error -> error
    end
  end

  defp request(operation, scope, key, auth, fingerprint, write, visible?, backfill) do
    case Request.run_with_status(
           operation,
           scope,
           key,
           %{actor: auth.actor_id, manuscript: fingerprint},
           write
         ) do
      {:ok, {:replayed, receipt}} ->
        replay =
          receipt
          |> backfill.()
          |> Map.take(~w(id fact_id habit_id revision_id content_seq content_document_id))

        {:ok, {:unchanged, Map.put(replay, "result", "replayed"), visible?}}

      {:ok, {:created, %{"result" => "unchanged"} = receipt}} ->
        {:ok, {:unchanged, receipt, visible?}}

      {:ok, {:created, receipt}} ->
        {:ok, {:changed, receipt, visible?}}

      error ->
        error
    end
  end

  defp backfill_registered_content_document_id(
         _repo,
         _type,
         %{"content_document_id" => id} = receipt
       )
       when is_binary(id),
       do: receipt

  defp backfill_registered_content_document_id(repo, type, receipt) do
    id = receipt["id"] || receipt[resource_key(type)]

    case id && Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        doc_id =
          repo.one(
            from f in Fact.of_type(type),
              join: d in Document,
              on: d.id == f.document_id and not d.is_native and d.content_format == :blocks_v2,
              where: f.id == ^uuid and f.content_source == :dedicated,
              select: f.document_id
          )

        maybe_backfill_content_document_id(receipt, doc_id)

      _ ->
        receipt
    end
  end

  defp maybe_backfill_content_document_id(%{"content_document_id" => id} = receipt, _doc_id)
       when is_binary(id),
       do: receipt

  defp maybe_backfill_content_document_id(receipt, doc_id) when is_binary(doc_id),
    do: Map.put(receipt, "content_document_id", doc_id)

  defp maybe_backfill_content_document_id(receipt, _doc_id), do: receipt

  defp create(repo, auth, type, audit, source) do
    with {:ok, doc} <- Content.dedicated_document(repo),
         {:ok, record} <-
           repo.insert(%Fact{
             type: type,
             content_source: :dedicated,
             document_id: doc.id,
             actor_id: auth.actor_id,
             registered_at: DateTime.utc_now(),
             registered_via: audit
           }),
         {:ok, revision} <- write(repo, auth, record, nil, source, audit, :create) do
      {:ok,
       receipt(record, revision, "submitted")
       |> Map.merge(%{
         resource_key(type) => record.id,
         "pending_revision_id" => revision.id,
         "current_revision_id" => nil
       })}
    end
  end

  defp write_proposal(repo, auth, record, input, source, canonical, channel) do
    with {:ok, {base, pending}} <- targets(repo, record, input) do
      case Enum.find([base, pending], &same?(&1, canonical)) do
        nil ->
          submit_proposal(repo, auth, record, base, source, channel)

        %{revision: revision} ->
          {:ok, receipt(record, revision, "unchanged")}
      end
    end
  end

  defp submit_proposal(repo, auth, record, base, source, channel) do
    audit = %{actor_id: auth.actor_id, channel: channel}

    with {:ok, revision} <- write(repo, auth, record, base, source, audit, :direct),
         do: {:ok, receipt(record, revision, "submitted")}
  end

  defp write(repo, auth, record, base, source, audit, event) do
    with {:ok, version} <- Content.append(repo, auth, record, base, source, event),
         {:ok, revision} <- insert_business_revision(repo, record, version, audit),
         {:ok, updated} <-
           repo.update(
             Changeset.change(record,
               pending_revision_id: revision.id,
               habit_content_seq: revision.habit_content_seq
             )
           ),
         :ok <- record_event(updated, revision, audit, event) do
      {:ok, revision}
    end
  end

  defp insert_business_revision(repo, record, version, audit) do
    seq = if record.type == :habit, do: (record.habit_content_seq || 0) + 1

    repo.insert(%FactRevision{
      fact_id: record.id,
      content_document_id: record.document_id,
      document_revision_id: version.id,
      base_revision_id: record.current_revision_id,
      proposed_at: DateTime.utc_now(),
      proposed_via: audit,
      habit_content_seq: seq
    })
  end

  defp record_event(record, revision, audit, event) do
    subject = %{
      resource_key(record.type) => record.id,
      "revision_id" => revision.id,
      "base_revision_id" => revision.base_revision_id,
      "current_revision_id" => record.current_revision_id,
      "pending_revision_id" => revision.id
    }

    confirmation = %{
      "revision_id" => revision.id,
      "expected_current_revision_id" => revision.base_revision_id
    }

    {subject, confirmation} = with_habit_sequence(record.type, revision, subject, confirmation)

    Change.record(
      record.type,
      record.id,
      if(event == :create, do: "created", else: "corrected"),
      subject,
      audit,
      confirmation
    )
  end

  defp with_habit_sequence(:fact, _revision, subject, confirmation), do: {subject, confirmation}

  defp with_habit_sequence(:habit, revision, subject, confirmation) do
    seq = revision.habit_content_seq
    {Map.put(subject, "content_seq", seq), Map.put(confirmation, "expected_content_seq", seq)}
  end

  defp find(repo, type, id, mode) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         query = from(f in Fact.of_type(type), where: f.id == ^id),
         %Fact{} = record <- repo.one(lock_record(query, mode)) do
      {:ok, record}
    else
      _ -> {:error, :not_found}
    end
  end

  defp lock_record(query, :locked), do: from(f in query, lock: "FOR UPDATE")
  defp lock_record(query, :shared), do: from(f in query, lock: "FOR SHARE")

  defp targets(_repo, %Fact{archived_at: time, type: type}, _) when not is_nil(time),
    do: {:error, archived(type)}

  defp targets(repo, record, input) do
    with :ok <- validate_pointers(repo, record, input),
         {:ok, base} <- optional_snapshot(repo, record, record.current_revision_id),
         {:ok, pending} <- optional_snapshot(repo, record, record.pending_revision_id) do
      {:ok, {base, pending}}
    end
  end

  defp validate_pointers(repo, record, input) do
    if record.current_revision_id == input.base_revision_id and
         record.pending_revision_id == input.expected_pending_revision_id and
         eligible?(repo, record), do: :ok, else: {:error, conflict(record.type)}
  end

  defp eligible?(_repo, %{current_revision_id: current}) when is_binary(current), do: true
  defp eligible?(_repo, %{pending_revision_id: pending}) when is_binary(pending), do: false

  defp eligible?(repo, %{id: id}) do
    repo.exists?(
      from r in FactRevision,
        where: r.fact_id == ^id and r.status == :rejected and is_nil(r.base_revision_id)
    )
  end

  defp optional_snapshot(_repo, _record, nil), do: {:ok, nil}

  defp optional_snapshot(repo, record, id) do
    case Content.fetch(repo, record, id) do
      {:error, :not_found} -> {:error, :content_integrity_error}
      answer -> answer
    end
  end

  defp same?(nil, _), do: false
  defp same?(snapshot, canonical), do: Map.take(snapshot, [:title, :markdown]) == canonical

  defp receipt(record, revision, result) do
    data = %{"id" => record.id, "revision_id" => revision.id, "result" => result}

    data =
      if is_binary(record.document_id),
        do: Map.put(data, "content_document_id", record.document_id),
        else: data

    if record.type == :habit,
      do: Map.put(data, "content_seq", revision.habit_content_seq),
      else: data
  end

  defp side(nil, _), do: nil

  defp side(snapshot, canonical) do
    %{
      revision_id: snapshot.revision.id,
      title_diff: diff(snapshot.title, canonical.title),
      markdown_diff: diff(snapshot.markdown, canonical.markdown)
    }
  end

  defp diff("", ""), do: []
  defp diff(text, text), do: [%{op: :equal, text: text}]

  defp diff(before, after_text) do
    left = String.split(before, ~r/(?<=\n)/u, trim: true)
    right = String.split(after_text, ~r/(?<=\n)/u, trim: true)

    ops =
      if length(left) + length(right) <= 1_500,
        do: List.myers_difference(left, right),
        else: [del: left, ins: right]

    for {op, lines} <- ops, lines != [], do: %{op: diff_name(op), text: Enum.join(lines)}
  end

  defp diff_name(:eq), do: :equal
  defp diff_name(:ins), do: :add
  defp diff_name(:del), do: :remove

  defp put_sequence(view, :habit, seq), do: Map.put(view, :content_seq, seq)
  defp put_sequence(view, :fact, _seq), do: view
  defp agent_caller({:mcp, _, _, _}), do: :ok
  defp agent_caller(_), do: {:error, :knowledge_agent_required}
  defp channel({:mcp, _, _, _}), do: "mcp"
  defp channel({:web, _, _}), do: "http_api"
  defp action(type), do: "tool:#{type}-propose_correction"
  defp resource_key(:fact), do: "fact_id"
  defp resource_key(:habit), do: "habit_id"
  defp conflict(:fact), do: :fact_revision_conflict
  defp conflict(:habit), do: :habit_revision_conflict
  defp archived(:fact), do: :fact_archived
  defp archived(:habit), do: :habit_archived
end
