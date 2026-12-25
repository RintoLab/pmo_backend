defmodule RintoPMO.DraftBookWriteConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory, only: [insert: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Actors
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.{Document, DocumentRevision, RevisionDiscussion, RevisionEvent}
  alias RintoPMO.MCPCredentials
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMO.Repo
  alias RintoPMO.Reviews
  alias RintoPMO.Reviews.DocumentRevision, as: BookRevision
  alias RintoPMO.Reviews.{DraftBook, ReviewDocument}

  @create "tool:draft_book-document_create"
  @edit "tool:draft_book-document_update"
  @show "tool:draft_book-show_document"
  @discussion "tool:draft_book-create_annotation"

  setup do
    supervisor = start_supervised!(Task.Supervisor)
    data = Sandbox.unboxed_run(Repo, &seed/0)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> cleanup(data) end) end)
    Map.put(data, :supervisor, supervisor)
  end

  test "two real connections using the same base commit only one business version and one event",
       c do
    initial = with_db(fn -> create(c) end)
    caller = self()

    second =
      with_db(fn ->
        {:ok, task} =
          Repo.transact(fn ->
            Repo.one!(from b in Reviews.Review, where: b.id == ^c.book.id, lock: "FOR UPDATE")
            owner = pg_pid()

            task =
              async(c, fn ->
                send(caller, {:waiting_write, pg_pid()})

                DraftBook.update(c.second, c.book.id, initial.id, %{
                  base_version: 1,
                  title: "Second"
                })
              end)

            assert_receive {:waiting_write, pid}, 3_000
            waits_for(pid, owner)

            assert {:ok, %{version: 2}} =
                     DraftBook.update(c.first, c.book.id, initial.id, %{
                       base_version: 1,
                       title: "First"
                     })

            {:ok, task}
          end)

        task
      end)

    assert {:error, :stale_review_document} = Task.await(second, 5_000)

    with_db(fn ->
      assert Repo.get!(ReviewDocument, initial.id).version == 2
      assert counts(initial) == {2, 2, 2}
    end)
  end

  test "revocation ahead of the credential lock admits neither a version nor an event", c do
    initial = with_db(fn -> create(c) end)
    caller = self()

    writer =
      with_db(fn ->
        {:ok, task} =
          Repo.transact(fn ->
            assert :ok = MCPCredentials.revoke(c.issuer, elem(c.first, 2))
            owner = pg_pid()

            task =
              async(c, fn ->
                send(caller, {:waiting_write, pg_pid()})

                DraftBook.update(c.first, c.book.id, initial.id, %{
                  base_version: 1,
                  title: "Must not commit"
                })
              end)

            assert_receive {:waiting_write, pid}, 3_000
            waits_for(pid, owner)
            {:ok, task}
          end)

        task
      end)

    assert {:error, :unauthorized} = Task.await(writer, 5_000)

    with_db(fn ->
      assert Repo.get!(ReviewDocument, initial.id).version == 1
      assert counts(initial) == {1, 1, 1}
    end)
  end

  test "revocation after commit crops the successful receipt without rerunning the write", c do
    initial = with_db(fn -> create(c) end)
    parent = self()
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:rinto_pmo, :repo, :query],
        &__MODULE__.commit_barrier/4,
        {parent, ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)

    writer =
      async(c, fn ->
        Process.put(ref, true)

        DraftBook.update(c.first, c.book.id, initial.id, %{
          base_version: 1,
          title: "Committed title"
        })
      end)

    assert_receive {^ref, :committed, pid}, 5_000

    with_db(fn ->
      assert Repo.get!(ReviewDocument, initial.id).version == 2
      assert :ok = MCPCredentials.revoke(c.issuer, elem(c.first, 2))
    end)

    send(pid, {ref, :resume})
    assert {:ok, %{result: "committed"}} = Task.await(writer, 5_000)
    with_db(fn -> assert counts(initial) == {2, 2, 2} end)
  end

  test "a changed grant can remove a discussion's necessary full-text right before it writes",
       c do
    initial = with_db(fn -> create(c) end)
    parent = self()

    writer =
      with_db(fn ->
        {:ok, task} =
          Repo.transact(fn ->
            id = elem(c.first, 2)
            change = from cred in Credential, where: cred.id == ^id

            assert {1, _} =
                     Repo.update_all(change,
                       set: [capability_keys: [@create, @edit, @discussion]],
                       inc: [grant_revision: 1]
                     )

            holder = pg_pid()

            task =
              async(c, fn ->
                send(parent, {:discussion_write, pg_pid()})

                RevisionDiscussion.create_annotation(
                  c.first,
                  initial.document_id,
                  initial.document_revision_id,
                  %{"content" => "Must not be visible"},
                  error_mode: :mcp
                )
              end)

            assert_receive {:discussion_write, waiting}, 3_000
            waits_for(waiting, holder)
            {:ok, task}
          end)

        task
      end)

    assert {:error, :forbidden} = Task.await(writer, 5_000)

    with_db(fn ->
      refute Repo.exists?(
               from a in RintoPMO.Annotations.Annotation,
                 where: a.document_id == ^initial.document_id
             )

      assert counts(initial) == {1, 1, 1}
    end)
  end

  for {condition, expected} <- [disabled_actor: :unauthorized, archived_book: :review_archived] do
    test "#{condition} committed first prevents the waiting writer from saving", c do
      initial = with_db(fn -> create(c) end)
      parent = self()

      writer =
        with_db(fn ->
          {:ok, task} =
            Repo.transact(fn ->
              change_eligibility(c, unquote(condition))
              holder = pg_pid()

              task =
                async(c, fn ->
                  send(parent, {:eligibility_wait, pg_pid()})

                  DraftBook.update(c.first, c.book.id, initial.id, %{
                    base_version: 1,
                    title: "Do not write"
                  })
                end)

              assert_receive {:eligibility_wait, waiting}, 3_000
              waits_for(waiting, holder)
              {:ok, task}
            end)

          task
        end)

      assert {:error, unquote(expected)} = Task.await(writer, 5_000)

      with_db(fn ->
        assert Repo.get!(ReviewDocument, initial.id).version == 1
        assert counts(initial) == {1, 1, 1}
      end)
    end
  end

  test "failure to record the physical event rolls back the advanced draft head", c do
    initial = with_db(fn -> create(c) end)

    with_db(fn ->
      Repo.query!("""
      ALTER TABLE document_revision_events ADD CONSTRAINT test_draft_book_event_refusal
      CHECK (document_id <> '#{initial.document_id}'::uuid) NOT VALID
      """)
    end)

    try do
      assert_raise Ecto.ConstraintError, ~r/test_draft_book_event_refusal/, fn ->
        with_db(fn ->
          DraftBook.update(c.first, c.book.id, initial.id, %{base_version: 1, title: "No event"})
        end)
      end

      assert_unchanged(initial)
    after
      with_db(fn ->
        Repo.query!(
          "ALTER TABLE document_revision_events DROP CONSTRAINT test_draft_book_event_refusal"
        )
      end)
    end
  end

  test "a broken projection while building the receipt rolls back the completed append", c do
    initial = with_db(fn -> create(c) end)
    install_receipt_fault(initial.id)

    try do
      jobs = with_db(fn -> Repo.aggregate(Oban.Job, :count) end)

      assert {:error, :content_integrity_error} =
               with_db(fn ->
                 DraftBook.update(c.first, c.book.id, initial.id, %{
                   base_version: 1,
                   title: "No receipt"
                 })
               end)

      assert_unchanged(initial)
      assert with_db(fn -> Repo.aggregate(Oban.Job, :count) end) == jobs
    after
      with_db(fn ->
        Repo.query!("DROP TRIGGER test_draft_book_receipt_fault ON review_document_revisions")
        Repo.query!("DROP FUNCTION test_draft_book_receipt_fault()")
      end)
    end
  end

  test "failed position binding rolls back the appended physical version, event and index work",
       c do
    with_db(fn ->
      initial = create(c)
      missing = UUIDv7.generate()
      jobs = Repo.aggregate(Oban.Job, :count)
      documents = Repo.aggregate(Document, :count)

      assert {:error, :validation_error, %{attachments: [_]}} =
               DraftBook.create(c.first, c.book.id, %{
                 title: "Must roll back",
                 markdown: "![missing](rinto://attachment/#{missing})"
               })

      assert Repo.aggregate(Document, :count) == documents

      assert {:error, :validation_error, %{attachments: [_]}} =
               DraftBook.update(c.first, c.book.id, initial.id, %{
                 base_version: 1,
                 markdown: "![missing](rinto://attachment/#{missing})"
               })

      assert counts(initial) == {1, 1, 1}
      assert Repo.aggregate(Oban.Job, :count) == jobs
      assert Repo.get!(ReviewDocument, initial.id).version == 1

      assert Repo.one!(
               from r in DocumentRevision,
                 where: r.document_id == ^initial.document_id and r.is_latest
             ).id ==
               Repo.get!(BookRevision, initial.revision_id).document_revision_id
    end)
  end

  defp change_eligibility(c, :disabled_actor) do
    actor = Repo.get!(Actor, elem(c.first, 1))

    actor
    |> Ecto.Changeset.change(enabled: false, archived_at: DateTime.utc_now())
    |> Repo.update!()
  end

  defp change_eligibility(c, :archived_book), do: Reviews.set_archived(c.book.id, true)

  defp assert_unchanged(initial) do
    with_db(fn ->
      assert counts(initial) == {1, 1, 1}
      assert Repo.get!(ReviewDocument, initial.id).version == 1

      assert {:ok, %{title: "Initial", version: 1}} =
               Reviews.current_revision(initial.review_id, initial.id)
    end)
  end

  defp install_receipt_fault(item_id) do
    with_db(fn ->
      Repo.query!("""
      CREATE FUNCTION test_draft_book_receipt_fault() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.document_id = '#{item_id}'::uuid AND NEW.version > 1 THEN
          DELETE FROM document_blocks WHERE revision_id = NEW.document_revision_id AND role = 'title';
        END IF;
        RETURN NEW;
      END $$
      """)

      Repo.query!("""
      CREATE TRIGGER test_draft_book_receipt_fault AFTER INSERT ON review_document_revisions
      FOR EACH ROW EXECUTE FUNCTION test_draft_book_receipt_fault()
      """)
    end)
  end

  def commit_barrier(_event, _measurements, metadata, {parent, ref}) do
    if Process.get(ref) == true and String.downcase(metadata.query) == "commit" do
      Process.delete(ref)
      send(parent, {ref, :committed, self()})

      receive do
        {^ref, :resume} -> :ok
      after
        5_000 -> raise "test did not release commit barrier"
      end
    end
  end

  defp create(c) do
    {:ok, item} = DraftBook.create(c.first, c.book.id, %{title: "Initial", markdown: "first"})
    item
  end

  defp counts(item) do
    {
      Repo.aggregate(from(r in BookRevision, where: r.document_id == ^item.id), :count),
      Repo.aggregate(
        from(r in DocumentRevision, where: r.document_id == ^item.document_id),
        :count
      ),
      Repo.aggregate(from(e in RevisionEvent, where: e.document_id == ^item.document_id), :count)
    }
  end

  defp seed do
    owner = Actors.get_owner()
    issuer = owner || insert(:human_profile)
    agents = [insert(:multica_agent), insert(:multica_agent)]
    [first, second] = for agent <- agents, do: credential(issuer, agent)
    {:ok, book} = Reviews.create_review(%{title: "Synthetic transaction fixtures"})

    %{
      issuer: issuer,
      created_owner: is_nil(owner),
      agents: agents,
      first: first,
      second: second,
      book: book
    }
  end

  defp credential(issuer, agent) do
    keys = [@create, @edit, @show, @discussion]

    c =
      Repo.insert!(
        %Credential{
          actor_id: agent.id,
          issued_by_id: issuer.id,
          digest: :crypto.strong_rand_bytes(32),
          capability_keys: keys
        },
        log: false,
        telemetry_event: nil
      )

    {:mcp, agent.id, c.id, MapSet.new(keys)}
  end

  defp cleanup(c) do
    items = Repo.all(from d in ReviewDocument, where: d.review_id == ^c.book.id)

    for item <- items do
      ids =
        Repo.all(
          from r in DocumentRevision, where: r.document_id == ^item.document_id, select: r.id
        )

      Repo.delete_all(from j in Oban.Job, where: fragment("?->>'revision_id'", j.args) in ^ids)
      Repo.delete_all(from e in RevisionEvent, where: e.document_id == ^item.document_id)
      Repo.delete_all(from r in BookRevision, where: r.document_id == ^item.id)
      Repo.delete!(item)
      Repo.delete!(Repo.get!(Document, item.document_id))
    end

    Repo.delete!(c.book)

    for caller <- [c.first, c.second],
        do: Repo.delete!(Repo.get!(Credential, elem(caller, 2), log: false), log: false)

    Enum.each(c.agents, &Repo.delete!/1)
    if c.created_owner, do: Repo.delete!(c.issuer)
  end

  defp pg_pid, do: Repo.query!("SELECT pg_backend_pid()").rows |> hd() |> hd()

  defp waits_for(waiter, owner) do
    waits_for(waiter, owner, System.monotonic_time(:millisecond) + 3_000)
  end

  defp waits_for(waiter, owner, deadline) do
    if Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2::integer))", [owner, waiter]).rows ==
         [[false]] do
      assert System.monotonic_time(:millisecond) < deadline,
             "independent writer did not wait for the expected database lock"

      waits_for(waiter, owner, deadline)
    end
  end

  defp async(c, operation),
    do: Task.Supervisor.async_nolink(c.supervisor, fn -> with_db(operation) end)

  defp with_db(operation), do: Sandbox.unboxed_run(Repo, operation)
end
