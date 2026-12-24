defmodule RintoPMO.RequirementSchedulingConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Calendar
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Scheduling, StatusEntry}

  test "independent transactions dragging a parent and its leaf commit one addition total" do
    {root, leaf} =
      db(fn ->
        root = insert(:requirement)
        leaf = insert(:requirement, parent_id: root.id)

        assert {:ok, _} =
                 Estimates.replace(leaf.id, %{
                   "optimistic" => 65,
                   "likely" => 65,
                   "pessimistic" => 65,
                   "complexity" => 1,
                   "difficulty" => 1
                 })

        {root, leaf}
      end)

    on_exit(fn ->
      db(fn -> cleanup_requirements([leaf, root]) end)
    end)

    caller = self()
    commands = [{root.id, "2026-10-16"}, {leaf.id, "2026-10-19"}, {leaf.id, "2026-10-20"}]

    tasks =
      for {id, day} <- commands do
        Task.async(fn ->
          send(caller, {:ready, self()})

          receive do
            :start -> db(fn -> Scheduling.request(id, %{"planned_start_on" => day}) end)
          end
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :start))
    results = Enum.map(Task.await_many(tasks, 10_000), fn {:ok, result} -> result end)
    leaf_id = leaf.id

    assert [%{requirement_id: ^leaf_id, planned_start_on: day}] =
             Enum.flat_map(results, & &1.added)

    assert Enum.sum_by(results, & &1.skipped_count) == 2
    assert db(fn -> Repo.reload!(leaf).planned_start_on end) == day

    assert %{^leaf_id => [%{minutes: 65}]} =
             db(fn -> Scheduling.by_requirement(~D[2026-10-16], ~D[2026-10-20]) end)
  end

  test "independent requirements cannot reserve the same remaining 70 minutes" do
    friday = ~D[2026-10-16]
    monday = ~D[2026-10-19]

    leaves =
      db(fn ->
        {:ok, _} = Calendar.put_leave(friday, 410)

        for _ <- 1..2 do
          row = insert(:requirement)

          assert {:ok, _} =
                   Estimates.replace(row.id, %{
                     "optimistic" => 70,
                     "likely" => 70,
                     "pessimistic" => 70,
                     "difficulty" => 1,
                     "complexity" => 1
                   })

          row
        end
      end)

    on_exit(fn ->
      db(fn ->
        cleanup_requirements(leaves)
        Calendar.delete_leave(friday)
      end)
    end)

    caller = self()

    tasks =
      for row <- leaves do
        Task.async(fn ->
          send(caller, {:ready, self()})

          receive do
            :start ->
              db(fn -> Scheduling.request(row.id, %{"planned_start_on" => "2026-10-16"}) end)
          end
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :start))
    assert Enum.all?(Task.await_many(tasks, 10_000), &match?({:ok, %{added_count: 1}}, &1))

    reservations = db(fn -> Scheduling.by_requirement(friday, monday) end)
    assert Enum.sort(Map.keys(reservations)) == Enum.sort(Enum.map(leaves, & &1.id))

    assert [%{day: ^friday, minutes: 70}, %{day: ^monday, minutes: 70}] =
             reservations |> Map.values() |> List.flatten() |> Enum.sort_by(& &1.day, Date)
  end

  for first <- [:schedule, :close], subject <- [:subtree, :leaf] do
    @first first
    @subject subject
    test "racing #{@subject} close and drag with #{@first} taking the lock first" do
      {actor, root, leaf} = closing_fixture()
      closed = if @subject == :subtree, do: root, else: leaf
      caller = self()

      operations = %{
        schedule: fn ->
          Scheduling.request(leaf.id, %{"planned_start_on" => "2026-10-16"})
        end,
        close: fn ->
          Lifecycle.transition(closed.id, actor, :rest, %{
            "command_id" => Ecto.UUID.generate(),
            "expected_sequence" => 1,
            "to_status" => "cancelled"
          })
        end
      }

      first = operations[@first]
      second = operations[if(@first == :schedule, do: :close, else: :schedule)]

      winner =
        Task.async(fn -> db(fn -> hold_tree_lock(caller, first) end) end)

      assert_receive :tree_locked, 5_000

      racer =
        Task.async(fn ->
          db(fn ->
            send(caller, :racing)
            second.()
          end)
        end)

      assert_receive :racing, 5_000
      send(winner.pid, :proceed)

      [first_result, second_result] = Task.await_many([winner, racer], 10_000)
      assert {:ok, _} = first_result

      case @first do
        :schedule ->
          assert {:ok, %{added_count: 1}} = first_result
          assert {:ok, %{to_status: :cancelled}} = second_result

        :close ->
          assert {:ok, %{to_status: :cancelled}} = first_result
          assert {:error, :bad_request, %{id: _}} = second_result
      end

      db(fn ->
        assert Repo.reload!(closed).status == :cancelled
        if @subject == :subtree, do: assert(Repo.reload!(leaf).status == :backlog)

        bookings = Scheduling.by_requirement(~D[2026-10-16], ~D[2026-10-20])
        leaf_id = leaf.id

        if @first == :schedule and @subject == :subtree do
          assert Repo.reload!(leaf).planned_start_on == ~D[2026-10-16]
          assert %{^leaf_id => [%{day: ~D[2026-10-16], minutes: 10}]} = bookings
        else
          assert Repo.reload!(leaf).planned_start_on == nil
          assert bookings == %{}
        end
      end)
    end
  end

  defp hold_tree_lock(caller, operation) do
    {:ok, outcome} =
      Repo.transact(fn ->
        Lifecycle.lock_tree()
        send(caller, :tree_locked)

        receive do
          :proceed -> {:ok, operation.()}
        end
      end)

    outcome
  end

  defp closing_fixture do
    {actor, root, leaf} =
      db(fn ->
        actor = insert(:human_profile)

        root = RintoPMO.Factory.insert(:requirement, title: "Closing")
        leaf = RintoPMO.Factory.insert(:requirement, title: "Racing", parent_id: root.id)
        assert {:ok, _} = Lifecycle.record_creation(root, actor.id, :rest)
        assert {:ok, _} = Lifecycle.record_creation(leaf, actor.id, :rest)

        assert {:ok, _} =
                 Estimates.replace(leaf.id, %{
                   "optimistic" => 10,
                   "likely" => 10,
                   "pessimistic" => 10,
                   "complexity" => 1,
                   "difficulty" => 1
                 })

        {actor, root, leaf}
      end)

    on_exit(fn ->
      db(fn ->
        ids = [root.id, leaf.id]
        entries = from(e in StatusEntry, where: e.requirement_id in ^ids)

        {_, jobs} =
          Repo.delete_all(
            from r in Receipt,
              where: r.source == "pmo" and r.payload["requirement_id"] in ^ids,
              select: r.job_id
          )

        Repo.delete_all(from j in Oban.Job, where: j.id in ^jobs)
        Repo.delete_all(entries)
        cleanup_requirements([leaf, root])
        Repo.delete!(actor)
      end)
    end)

    {actor, root, leaf}
  end

  defp cleanup_requirements(reqs) do
    doc_ids = reqs |> Enum.map(& &1.document_id) |> Enum.reject(&is_nil/1)

    actor_ids =
      if doc_ids == [] do
        []
      else
        Repo.all(
          from r in RintoPMO.Documents.DocumentRevision,
            where: r.document_id in ^doc_ids,
            select: r.creator_id,
            distinct: true
        )
      end

    Enum.each(reqs, &Repo.delete!/1)

    if doc_ids != [] do
      rev_ids =
        Repo.all(
          from r in RintoPMO.Documents.DocumentRevision,
            where: r.document_id in ^doc_ids,
            select: r.id
        )

      Repo.delete_all(
        from j in Oban.Job,
          where: fragment("?->>'revision_id'", j.args) in ^rev_ids
      )

      Repo.delete_all(
        from e in RintoPMO.Documents.RevisionEvent, where: e.document_id in ^doc_ids
      )

      Repo.delete_all(from d in RintoPMO.Documents.Document, where: d.id in ^doc_ids)
    end

    if actor_ids != [] do
      Repo.delete_all(
        from a in RintoPMO.Actors.Actor, where: a.id in ^actor_ids and a.kind == :agent
      )
    end
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
