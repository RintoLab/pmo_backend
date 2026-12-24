defmodule RintoPMOWeb.MCP.KnowledgeAuthorizationRaceTest do
  use ExUnit.Case,
    async: false,
    parameterize: [
      %{type: :fact, operation: :bind_label},
      %{type: :habit, operation: :unbind_label}
    ]

  import Ecto.Query
  import Mox
  import RintoPMO.Factory
  import RintoPMOWeb.MCPHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Actors.Actor
  alias RintoPMO.{AIMock, LegacyKnowledgeFixture, MCPCredentials, PropertyFixture, Repo}

  alias RintoPMO.Documents.{
    Chunk,
    ChunkIndex,
    ChunkIndexState,
    Document,
    DocumentBlock,
    DocumentRevision
  }

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Change, Fact, FactRevision, Labels}
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMO.Properties.Property
  alias RintoPMOWeb.MCP.Servers.All

  setup :verify_on_exit!

  setup c do
    fixture = db(fn -> create_fixture(c.type, c.operation) end)
    on_exit(fn -> db(fn -> cleanup(fixture) end) end)
    fixture
  end

  test "loss of original credential commits first: no binding change, audit, or receipt", c do
    assert_before_write(
      c,
      fn -> MCPCredentials.revoke(c.owner, c.credential.id) end,
      "unauthorized"
    )
  end

  test "loss of Actor eligibility commits first: no binding change, audit, or receipt", c do
    assert_before_write(
      c,
      fn ->
        c.agent
        |> Ecto.Changeset.change(enabled: false, archived_at: DateTime.utc_now())
        |> Repo.update!()

        :ok
      end,
      "unauthorized"
    )
  end

  test "loss of write key commits first: no binding change, audit, or receipt", c do
    assert_before_write(
      c,
      fn ->
        c.credential
        |> Ecto.Changeset.change(capability_keys: [c.list_key], grant_revision: 2)
        |> Repo.update!()

        :ok
      end,
      "forbidden"
    )
  end

  test "write commits once before revocation and returns only the committed receipt", c do
    parent = self()
    ref = make_ref()

    try do
      {task, _backend} =
        contender(fn ->
          :ok =
            :telemetry.attach(
              ref,
              Repo.config()[:telemetry_prefix] ++ [:query],
              &__MODULE__.after_commit/4,
              {ref, parent, self()}
            )

          write(c)
        end)

      assert_receive {^ref, :committed, pid}, 5_000
      assert :ok = db(fn -> MCPCredentials.revoke(c.owner, c.credential.id) end)
      send(pid, {ref, :resume})
      assert {:ok, %{result: "committed"}} = Task.await(task)
      assert {:error, %FastestMCP.Error{code: :unauthorized}} = db(fn -> write(c) end)
      assert_state(c, not c.initial, 1)
    after
      :telemetry.detach(ref)
    end
  end

  test "a reranked list in flight cannot return content after original credential revocation",
       c do
    assert_list_stops(c, :rerank)
  end

  test "loss after query embedding prevents sending content to the reranker", c do
    assert_list_stops(c, :embed_query)
  end

  defp assert_list_stops(c, stage) do
    parent = self()

    expect(AIMock, :embed_query, fn "lease" ->
      if stage == :embed_query, do: pause(parent, :embed_query)
      {:ok, vector()}
    end)

    if stage == :rerank do
      expect(AIMock, :rerank, fn "lease", ["private fixture"] ->
        pause(parent, :rerank)
        {:ok, [%{index: 0, score: 0.9}]}
      end)
    end

    {task, _backend} =
      contender(fn ->
        receive do
          :read ->
            call(All, "#{c.type}-list", %{"q" => "lease", "limit" => 1, "view" => "full"}, c.auth)
        end
      end)

    allow(AIMock, self(), task.pid)
    send(task.pid, :read)
    assert_receive {^stage, pid}, 5_000
    assert :ok = db(fn -> MCPCredentials.revoke(c.owner, c.credential.id) end)
    send(pid, :resume)
    refusal = refusal!(Task.await(task))
    assert refusal =~ "unauthorized"
    refute refusal =~ "private fixture"
    refute refusal =~ c.id
  end

  defp pause(parent, stage) do
    send(parent, {stage, self()})

    receive do
      :resume -> :ok
    after
      10_000 -> raise "inference barrier timed out"
    end
  end

  defp assert_before_write(c, invalidate, error) do
    {:ok, task} = db(fn -> Repo.transact(fn -> invalidate_and_hold(c, invalidate) end) end)

    assert refusal!(Task.await(task)) =~ error
    assert_state(c, c.initial, 0)
  end

  defp invalidate_and_hold(c, invalidate) do
    assert :ok = invalidate.()
    {task, pg} = contender(fn -> write(c) end)
    wait_until_blocked(pg, backend())
    {:ok, task}
  end

  defp assert_state(c, bound?, events) do
    action = if bound?, do: "label_bound", else: "label_unbound"

    db(fn ->
      assert {:ok, bindings} = Labels.list_for(c.type, c.id)
      assert Enum.map(bindings, & &1.id) == if(bound?, do: [c.label.id], else: [])

      assert Enum.map(Change.list(c.type, c.id), & &1.action) == List.duplicate(action, events)

      assert Repo.aggregate(receipts(c.id), :count) == events
    end)
  end

  defp write(c),
    do: call(All, "#{c.type}-#{c.operation}", %{"id" => c.id, "label_id" => c.label.id}, c.auth)

  def after_commit(_, _, %{query: "commit", result: {:ok, _}}, {ref, parent, task}) do
    if self() == task or task in Process.get(:"$callers", []) do
      send(parent, {ref, :committed, self()})

      receive do
        {^ref, :resume} -> :ok
      after
        10_000 -> raise "commit barrier timed out"
      end
    end
  end

  def after_commit(_, _, _, _), do: :ok

  defp create_fixture(type, operation) do
    owner = insert(:human_profile)
    agent = insert(:multica_agent)
    list_key = "tool:#{type}-list"
    keys = [list_key, "tool:#{type}-#{operation}"]
    {:ok, credential, token} = issue(owner, agent.id, keys)
    # Another active credential with the same authority must never replace the original.
    {:ok, other, _} = issue(owner, agent.id, keys)
    {:ok, label} = PropertyFixture.label("label-race-#{UUIDv7.generate()}", "example")
    record = LegacyKnowledgeFixture.import_snapshot(fn -> legacy_current(type, agent.id) end)
    initial = operation == :unbind_label
    if initial, do: assert({:ok, _} = Labels.bind(type, record.id, {:id, label.id}))

    %{
      owner: owner,
      agent: agent,
      credential: credential,
      other: other,
      type: type,
      operation: operation,
      list_key: list_key,
      auth: %{"authorization" => "Bearer " <> token},
      id: record.id,
      label: label,
      initial: initial
    }
  end

  defp legacy_current(type, actor) do
    now = DateTime.utc_now()
    seq = if type == :habit, do: 1

    doc =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    phys =
      Repo.insert!(%DocumentRevision{
        document_id: doc.id,
        creator_id: actor
      })

    Repo.insert!(%DocumentBlock{
      revision_id: phys.id,
      block_id: UUIDv7.generate(),
      position: 0,
      role: :title,
      content: "Source",
      actor_id: actor
    })

    body_block =
      Repo.insert!(%DocumentBlock{
        revision_id: phys.id,
        block_id: UUIDv7.generate(),
        position: 1,
        role: :body,
        content: "private fixture",
        actor_id: actor
      })

    profile = ChunkIndex.profile()

    Repo.insert!(%ChunkIndexState{
      revision_id: phys.id,
      index_profile: profile,
      state: :ready
    })

    Repo.insert!(%Chunk{
      document_id: doc.id,
      revision_id: phys.id,
      document_block_id: body_block.id,
      start_byte: 0,
      end_byte: byte_size("private fixture"),
      index_profile: profile,
      embedding: Pgvector.new(vector())
    })

    record =
      Repo.insert!(%Fact{
        type: type,
        content_source: :dedicated,
        document_id: doc.id,
        habit_content_seq: seq,
        actor_id: actor,
        registered_at: now,
        registered_via: %{}
      })

    revision =
      Repo.insert!(%FactRevision{
        fact_id: record.id,
        content_document_id: doc.id,
        document_revision_id: phys.id,
        habit_content_seq: seq,
        proposed_at: now,
        proposed_via: %{},
        status: :confirmed,
        reviewed_at: now
      })

    record |> Ecto.Changeset.change(current_revision_id: revision.id) |> Repo.update!()
  end

  defp cleanup(c) do
    ids = Repo.all(from(r in receipts(c.id), select: r.id))
    Repo.delete_all(from(j in Oban.Job, where: fragment("?->>'receipt_id'", j.args) in ^ids))
    Repo.delete_all(receipts(c.id))
    wire = Ecto.UUID.dump!(c.id)
    Repo.delete_all(from(r in "knowledge_changes", where: r.resource_id == ^wire))
    {schema, fk} = Labels.binding_schema(c.type)
    Repo.delete_all(from(b in schema, where: field(b, ^fk) == ^c.id))
    fact = Repo.get!(Fact, c.id)
    Repo.update_all(from(f in Fact, where: f.id == ^c.id), set: [current_revision_id: nil])
    Repo.delete_all(from(r in FactRevision, where: r.fact_id == ^c.id))
    Repo.delete!(fact)

    if fact.document_id do
      Repo.delete_all(from(d in RintoPMO.Documents.Document, where: d.id == ^fact.document_id))
    end

    label = Repo.delete!(Repo.get!(RintoPMO.Knowledge.Label, c.label.id))
    Repo.delete!(Repo.get!(Property, label.property_id))
    Repo.delete_all(from(g in Credential, where: g.id in ^[c.credential.id, c.other.id]))
    Repo.delete!(Repo.get!(Actor, c.agent.id))
    Repo.delete!(c.owner)
  end

  defp receipts(id),
    do: from(r in Receipt, where: fragment("?->>'resource_id'", r.payload) == ^id)

  defp vector, do: [1.0 | List.duplicate(0.0, 1_023)]
  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
  defp backend, do: Repo.query!("SELECT pg_backend_pid()").rows |> hd() |> hd()

  defp contender(fun) do
    parent = self()

    task =
      Task.async(fn ->
        db(fn ->
          send(parent, {:backend, self(), backend()})
          fun.()
        end)
      end)

    pid = task.pid
    assert_receive {:backend, ^pid, backend}, 5_000
    {task, backend}
  end

  defp wait_until_blocked(waiter, holder) do
    assert Enum.any?(1..300, fn _ ->
             case Repo.query!("SELECT $2 = ANY(pg_blocking_pids($1))", [waiter, holder]).rows do
               [[true]] ->
                 true

               _ ->
                 Process.sleep(10)
                 false
             end
           end)
  end
end
