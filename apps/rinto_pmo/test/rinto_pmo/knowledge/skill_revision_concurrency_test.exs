defmodule RintoPMO.Knowledge.SkillRevisionConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Skill, SkillRevision, SkillRevisions}
  alias RintoPMO.Repo

  test "only one writer on separate database connections can append from the same base" do
    attrs = %{name: "Skill", summary: "Same base", body: "Base body"}
    assert {:ok, {audits, %{id: id, revision_id: base}}} = seed(attrs)

    on_exit(fn ->
      db(fn ->
        Repo.update_all(from(s in Skill, where: s.id == ^id), set: [current_revision_id: nil])
        Repo.delete_all(from r in SkillRevision, where: r.skill_id == ^id)
        Repo.delete_all(from s in Skill, where: s.id == ^id)

        receipts = from r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^id)
        jobs = Repo.all(from r in receipts, select: r.job_id)
        Repo.delete_all(receipts)
        Repo.delete_all(from j in Oban.Job, where: j.id in ^jobs)

        wire = Ecto.UUID.dump!(id)
        Repo.delete_all(from c in "knowledge_changes", where: c.resource_id == ^wire)
        actors = Enum.map(audits, & &1.actor_id)
        Repo.delete_all(from a in RintoPMO.Actors.Actor, where: a.id in ^actors)
      end)
    end)

    parent = self()

    tasks =
      for {audit, number} <- Enum.with_index(audits, 1) do
        Task.async(fn ->
          db(fn ->
            send(parent, {:ready, self()})

            receive do
              :append ->
                input =
                  Map.merge(attrs, %{
                    skill_id: id,
                    base_revision_id: base,
                    body: "Writer #{number}"
                  })

                SkillRevisions.create(input, audit)
            end
          end)
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :append))

    outcomes = Enum.zip(["Writer 1", "Writer 2"], Task.await_many(tasks))

    assert [{body, {:ok, %{id: ^id, content_seq: 2, revision_id: next}}}] =
             Enum.filter(outcomes, &match?({_, {:ok, _}}, &1))

    assert [{_, {:error, :skill_revision_conflict, %{current_revision_id: ^next}}}] =
             Enum.filter(outcomes, &match?({_, {:error, _, _}}, &1))

    assert {:ok,
            %{
              revision_id: ^next,
              body: ^body,
              revisions: [%{revision_id: ^next}, %{revision_id: ^base}]
            }} =
             db(fn -> SkillRevisions.show(%{id: id, include_revisions: true}) end)

    assert db(fn ->
             Repo.aggregate(from(r in SkillRevision, where: r.skill_id == ^id), :count)
           end) == 2
  end

  defp seed(attrs), do: db(fn -> Repo.transact(fn -> seed_in_transaction(attrs) end) end)

  defp seed_in_transaction(attrs) do
    audits = Enum.map(1..2, fn _ -> %{actor_id: insert(:multica_agent).id, channel: "mcp"} end)
    with {:ok, skill} <- SkillRevisions.create(attrs, hd(audits)), do: {:ok, {audits, skill}}
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
