defmodule RintoPMO.Documents.DraftPublishConcurrencyTest do
  use ExUnit.Case, async: false

  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{Documents, Repo}
  alias RintoPMO.Documents.BlockOps

  test "two independent agent transactions on one draft base yield one revision and one stale conflict" do
    {project, agents, document} =
      Sandbox.unboxed_run(Repo, fn ->
        project = insert(:project)
        agents = insert_list(2, :multica_agent)

        # Seed the base without emitting a document.created event outside
        # the sandbox; the racing writes still use the full revision path.
        document = insert(:document, project: project, kind: :rfc)
        revision = insert(:document_revision, document: document, title: "Draft")
        insert(:document_block, revision: revision, actor: hd(agents), content: "Original")

        {project, agents, Documents.get_document!(document.id)}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete!(document)
        Enum.each(agents, &Repo.delete!/1)
        Repo.delete!(project)
      end)
    end)

    parent = self()
    base = document.latest_revision
    [block] = base.blocks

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

            Documents.create_revision(document, %{
              base_revision_id: base.id,
              block_ops: BlockOps.credit(operations, actor.id)
            })
          end)
        end)
      end)

    Enum.each(tasks, fn %{pid: pid} -> assert_receive {:ready, ^pid}, 2_000 end)
    Enum.each(tasks, &send(&1.pid, :publish))
    outcomes = Task.await_many(tasks)

    assert [{:ok, next}] = Enum.filter(outcomes, &match?({:ok, _}, &1))
    assert {:error, :stale_document, %{current_revision_id: next.id}} in outcomes
    assert next.parent_id == base.id
    assert [%{content: text, actor_id: author}] = next.blocks
    assert Enum.any?(agents, &(&1.id == author and &1.name == text))

    Sandbox.unboxed_run(Repo, fn ->
      assert Enum.map(Documents.list_revisions(document), & &1.id) == [next.id, base.id]
      assert Documents.get_document!(document.id).status == :draft
    end)
  end
end
