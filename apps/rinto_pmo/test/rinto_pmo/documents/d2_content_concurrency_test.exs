defmodule RintoPMO.Documents.D2ContentConcurrencyTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox

  alias RintoPMO.Documents.{
    ContentBlocks,
    Document,
    DocumentBlock,
    DocumentRevision,
    NativeDocuments,
    RevisionEvent
  }

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Repo

  test "independent transactions on the same head commit one Creator and one event" do
    supervisor = start_supervised!(Task.Supervisor)
    {first, second, document, head} = Sandbox.unboxed_run(Repo, &seed/0)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> clean(document, [first, second]) end) end)

    args = %{
      "scope" => "native",
      "scope_binding_id" => document.scope_binding_id,
      "base_revision_id" => head.id,
      "intent" => "publish_now",
      "expected_mode" => "direct"
    }

    assert {:ok, {winner, contender}} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transact(fn ->
                 Repo.one!(from d in Document, where: d.id == ^document.id, lock: "FOR UPDATE")
                 caller = self()
                 holder = pg_pid()

                 contender =
                   Task.Supervisor.async_nolink(supervisor, fn ->
                     Sandbox.unboxed_run(Repo, fn ->
                       send(caller, {:started, pg_pid()})

                       edit = %{
                         "block_ops" => [
                           %{
                             "op" => "update",
                             "block_id" => List.last(head.blocks).block_id,
                             "content" => "Second actor"
                           }
                         ]
                       }

                       NativeDocuments.update_content(document.id, second, Map.merge(args, edit))
                     end)
                   end)

                 assert_receive {:started, backend}, 3_000
                 await_lock(backend, holder, System.monotonic_time(:millisecond) + 3_000)

                 assert {:ok, %{outcome: :published, revision: winner}} =
                          NativeDocuments.update_content(
                            document.id,
                            first,
                            Map.put(args, "title", "First actor")
                          )

                 {:ok, {winner, contender}}
               end)
             end)

    assert {:error, :stale_document, %{current_revision_id: id}} = Task.await(contender, 5_000)
    assert id == winner.id

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.aggregate(
               from(r in DocumentRevision, where: r.document_id == ^document.id),
               :count
             ) == 2

      assert [recorded] = Repo.all(from e in RevisionEvent, where: e.document_id == ^document.id)
      assert recorded.creator_id == first.id and recorded.revision_id == winner.id
      assert Enum.map(winner.blocks, & &1.block_id) == Enum.map(head.blocks, & &1.block_id)
      assert {"First actor", "Original body"} = ContentBlocks.title_and_markdown(winner.blocks)
    end)
  end

  defp seed do
    first = insert(:multica_agent)
    second = insert(:multica_agent)

    doc =
      Repo.insert!(%Document{
        content_format: :blocks_v2,
        locked: false,
        status: nil,
        kind: nil,
        scope_binding_id: UUIDv7.generate()
      })

    rev = Repo.insert!(%DocumentRevision{document_id: doc.id, creator_id: first.id})
    bodies = ContentBlocks.initialize(%{title: "Original", body: ["Original body"]}, first.id)

    blocks =
      for {body, position} <- Enum.with_index(bodies),
          do:
            Repo.insert!(
              struct(DocumentBlock, Map.merge(body, %{revision_id: rev.id, position: position}))
            )

    {first, second, doc, %{rev | blocks: blocks}}
  end

  defp clean(document, actors) do
    revision_ids =
      Repo.all(from r in DocumentRevision, where: r.document_id == ^document.id, select: r.id)

    receipts =
      Repo.all(from r in Receipt, where: fragment("?->>'document_id'", r.payload) == ^document.id)

    job_ids = Enum.map(receipts, & &1.job_id)
    receipt_ids = Enum.map(receipts, & &1.id)

    Repo.delete_all(
      from j in Oban.Job,
        where: j.id in ^job_ids or fragment("?->>'revision_id'", j.args) in ^revision_ids
    )

    Repo.delete_all(from r in Receipt, where: r.id in ^receipt_ids)
    Repo.delete_all(from e in RevisionEvent, where: e.document_id == ^document.id)
    Repo.delete!(document)
    Enum.each(actors, &Repo.delete!/1)
  end

  defp pg_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp await_lock(backend, holder, deadline) do
    case Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2))", [holder, backend]).rows do
      [[true]] ->
        :ok

      [[false]] ->
        assert System.monotonic_time(:millisecond) < deadline,
               "the second database connection did not wait for the head lock"

        await_lock(backend, holder, deadline)
    end
  end
end
