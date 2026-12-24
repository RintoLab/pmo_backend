defmodule RintoPMO.Documents.DraftPublishConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{Documents, Repo}
  alias RintoPMO.Documents.{DocumentRevision, NativeDocuments, RevisionEvent}
  alias RintoPMO.EventBus.Receipt

  test "two independent agent transactions on one draft base yield one revision and one stale conflict" do
    {agents, document} =
      Sandbox.unboxed_run(Repo, fn ->
        agents = insert_list(2, :multica_agent)

        {:ok, document} =
          NativeDocuments.create(hd(agents), %{
            "scope" => "native",
            "title" => "Draft",
            "markdown" => "Original"
          })

        {agents, document}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        revision_ids =
          Repo.all(from r in DocumentRevision, where: r.document_id == ^document.id, select: r.id)

        receipts =
          Repo.all(
            from r in Receipt, where: fragment("?->>'document_id'", r.payload) == ^document.id
          )

        job_ids = Enum.map(receipts, & &1.job_id)
        receipt_ids = Enum.map(receipts, & &1.id)

        Repo.delete_all(
          from j in Oban.Job,
            where: j.id in ^job_ids or fragment("?->>'revision_id'", j.args) in ^revision_ids
        )

        Repo.delete_all(from r in Receipt, where: r.id in ^receipt_ids)
        Repo.delete_all(from e in RevisionEvent, where: e.document_id == ^document.id)
        Repo.delete!(document)
        Enum.each(agents, &Repo.delete!/1)
      end)
    end)

    parent = self()
    base = document.latest_revision
    [_, block] = base.blocks

    tasks =
      Enum.map(agents, fn actor ->
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(parent, {:ready, self()})

            receive do
              :publish -> :ok
            end

            operations = [
              %{"op" => "update", "block_id" => block.block_id, "content" => actor.name}
            ]

            NativeDocuments.update_content(document.id, actor, %{
              "scope" => "native",
              "scope_binding_id" => document.scope_binding_id,
              "base_revision_id" => base.id,
              "expected_mode" => "direct",
              "intent" => "publish_now",
              "block_ops" => operations
            })
          end)
        end)
      end)

    Enum.each(tasks, fn %{pid: pid} -> assert_receive {:ready, ^pid}, 2_000 end)
    Enum.each(tasks, &send(&1.pid, :publish))
    outcomes = Task.await_many(tasks)

    assert [{:ok, %{outcome: :published, revision: next}}] =
             Enum.filter(outcomes, &match?({:ok, _}, &1))

    next_id = next.id

    assert Enum.any?(
             outcomes,
             &match?({:error, :stale_document, %{current_revision_id: ^next_id}}, &1)
           )

    assert next.parent_id == base.id
    assert [%{role: :title}, %{role: :body, content: text, actor_id: author}] = next.blocks
    assert Enum.any?(agents, &(&1.id == author and &1.name == text))

    Sandbox.unboxed_run(Repo, fn ->
      assert Enum.map(Documents.list_revisions(document), & &1.id) == [next.id, base.id]
    end)
  end
end
