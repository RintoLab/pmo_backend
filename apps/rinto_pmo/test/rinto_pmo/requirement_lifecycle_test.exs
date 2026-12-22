defmodule RintoPMO.RequirementLifecycleTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.EventBus.{ProcessEvent, Receipt, Routing}
  alias RintoPMO.Requirements

  alias RintoPMO.Requirements.{
    Calibration,
    Estimates,
    Lifecycle,
    Requirement,
    StatusEntry,
    Tracking
  }

  @type_name "requirement.status_changed"
  @base ~U[2026-01-01 09:00:00.000000Z]

  setup do
    %{
      owner: insert(:human_profile),
      reviewer: insert(:multica_agent)
    }
  end

  test "all 30 different-state edges succeed and all six same-state requests fail", ctx do
    statuses = [:backlog, :in_design, :todo, :in_progress, :done, :cancelled]
    assert Requirement.statuses() == statuses

    for from <- statuses, to <- statuses do
      r = requirement(ctx, %{title: "#{from} to #{to}"})
      retime(hd(Lifecycle.entries(r.id)), 0)
      if from != :backlog, do: step(ctx.reviewer, r, from, 0)

      seq = Repo.reload!(r).status_sequence
      attrs = fresh(r, to)

      if from == to do
        assert {:error, :invalid_requirement_transition} =
                 Lifecycle.transition(r.id, ctx.reviewer, :mcp, attrs)

        assert length(Lifecycle.entries(r.id)) == seq
      else
        assert {:ok,
                %{from_status: ^from, to_status: ^to, source: "mcp", occurred_at: occurred_at}} =
                 Lifecycle.transition(r.id, ctx.reviewer, :mcp, attrs)

        assert %{status: ^to, status_sequence: current_seq} = Repo.reload!(r)
        assert current_seq == seq + 1

        assert [
                 %{
                   sequence: 1,
                   from_status: nil,
                   to_status: :backlog,
                   source: "rest",
                   reported_minutes: nil
                 }
                 | _
               ] =
                 entries = Lifecycle.entries(r.id)

        assert Enum.map(entries, & &1.sequence) == Enum.to_list(1..current_seq)
        assert List.last(entries).occurred_at == occurred_at

        for {previous, next} <- Enum.zip(entries, tl(entries)) do
          assert previous.to_status == next.from_status
          refute DateTime.before?(next.occurred_at, previous.occurred_at)
        end
      end
    end
  end

  test "only a closed timing interval accepts a report; null and zero remain distinct", ctx do
    for {report, effective} <- [
          {nil, 60.0},
          {25, 25.0},
          {0, 0.0},
          {75, 75.0},
          {2_147_483_647, 2_147_483_647.0}
        ] do
      r = requirement(ctx, %{title: "Report #{inspect(report)}"})
      retime(hd(Lifecycle.entries(r.id)), 0)
      step(ctx.owner, r, :in_design, 0)

      assert {:ok, %{effective_minutes: provisional, as_of: cutoff}} = Tracking.status_log(r.id)
      assert provisional == DateTime.diff(cutoff, at(0), :microsecond) / 60_000_000

      assert %{reported_minutes: ^report} = step(ctx.owner, r, :todo, 60, report)
      assert {:ok, %{effective_minutes: ^effective, entries: entries}} = Tracking.status_log(r.id)
      assert List.last(entries).occurred_at == at(60)
    end

    for from <- [:backlog, :todo, :done, :cancelled] do
      r = requirement(ctx, %{title: "Untimed #{from}"})
      if from != :backlog, do: step(ctx.owner, r, from, 0)
      before = Lifecycle.entries(r.id)

      assert {:error, :validation_error, %{minutes: [_]}} =
               Lifecycle.transition(r.id, ctx.owner, :rest, fresh(r, :in_progress, 0))

      assert Lifecycle.entries(r.id) == before
    end
  end

  test "reports override only the interval being closed, including rework and timed switches",
       ctx do
    for {steps, total} <- [
          {[{:in_progress, 0, nil}, {:done, 45, nil}], 45.0},
          {[{:in_progress, 0, nil}, {:done, 45, 20}], 20.0},
          {[{:todo, 0, nil}, {:in_progress, 2880, nil}, {:done, 2890, nil}], 10.0},
          {[{:in_progress, 0, nil}, {:done, 45, 30}, {:in_progress, 55, nil}, {:todo, 75, 15}],
           45.0},
          {[{:in_progress, 0, nil}, {:in_design, 45, 30}, {:done, 55, nil}], 40.0}
        ] do
      r = requirement(ctx, %{title: "Timed intervals"})
      retime(hd(Lifecycle.entries(r.id)), 0)
      for {status, minute, report} <- steps, do: step(ctx.owner, r, status, minute, report)
      assert {:ok, %{effective_minutes: ^total}} = Tracking.status_log(r.id)
    end
  end

  test "rework totals 135 minutes; timing-to-timing closes and opens the right intervals", ctx do
    r = requirement(ctx, %{title: "Export", description: "Export and verify the CSV"})
    retime(hd(Lifecycle.entries(r.id)), 0)
    step(ctx.owner, r, :in_design, 0)
    step(ctx.owner, r, :todo, 15)
    assert {:ok, %{expected: 33}} = Estimates.replace(r.id, group(15, 30, 60, 3))
    step(ctx.owner, r, :in_progress, 15)
    step(ctx.owner, r, :todo, 75)
    step(ctx.owner, r, :in_progress, 1500)
    step(ctx.owner, r, :in_design, 1520)
    step(ctx.owner, r, :in_progress, 1550)
    step(ctx.owner, r, :done, 1560)

    assert {:ok, estimate} = Estimates.replace(r.id, group(30, 60, 120, 5, 4))
    assert %{expected: 65, difficulty: 5, complexity: 4} = estimate
    assert {:ok, %{effective_minutes: 135.0, entries: entries}} = Tracking.status_log(r.id)
    assert Enum.map(entries, & &1.sequence) == Enum.to_list(1..9)
    assert {:ok, %{estimate: ^estimate}} = Tracking.summary(r.id)
    refute Repo.exists?(RintoPMO.Tasks.Task)

    step(ctx.owner, r, :todo, 1600)
    step(ctx.owner, r, :in_progress, 1700)
    step(ctx.owner, r, :in_design, 1710, 5)
    step(ctx.owner, r, :done, 1720)
    assert {:ok, %{effective_minutes: 150.0}} = Tracking.status_log(r.id)
  end

  test "only open and done leaves contribute to budget, all unarchived leaves to actuals", ctx do
    p = requirement(ctx, %{title: "Parent"})
    open = requirement(ctx, %{title: "Open", parent_id: p.id})
    done = requirement(ctx, %{title: "Done", parent_id: p.id})
    cancelled = requirement(ctx, %{title: "Cancelled", parent_id: p.id})
    archived = requirement(ctx, %{title: "Archived", parent_id: p.id})

    for {leaf, final, report} <- [
          {open, :todo, 10},
          {done, :done, 25},
          {cancelled, :cancelled, 5},
          {archived, :done, 60}
        ] do
      retime(hd(Lifecycle.entries(leaf.id)), 0)
      step(ctx.owner, leaf, :in_design, 0)
      step(ctx.owner, leaf, final, 60, report)
    end

    assert {:ok, _} = Requirements.archive_requirement(archived)
    assert {:ok, _} = Estimates.replace(open.id, group(30, 30, 30, 1))

    assert {:ok, summary} = Tracking.summary(p.id)
    refute Map.has_key?(summary, :failed_leaves)

    assert %{
             completed_leaves: 1,
             cancelled_leaves: 1,
             total_leaves: 3,
             missing_estimates: 1,
             estimate: %{expected: 30},
             effective_minutes: 40.0
           } = summary

    assert {:ok, _} = Estimates.replace(cancelled.id, group(50, 50, 50, 1))
    assert {:ok, updated} = Tracking.summary(p.id)
    assert Map.delete(updated, :as_of) == Map.delete(summary, :as_of)

    assert {:ok, done_estimate} = Estimates.replace(done.id, group(30, 60, 120, 5))
    assert {:ok, %{missing_estimates: 0, estimate: %{expected: 95}}} = Tracking.summary(p.id)
    assert {:ok, _} = Requirements.archive_requirement(done)
    assert {:ok, %{effective_minutes: 25.0, estimate: ^done_estimate}} = Tracking.summary(done.id)

    assert {:ok, %{completed_leaves: 0, effective_minutes: 15.0, estimate: %{expected: 30}}} =
             Tracking.summary(p.id)
  end

  test "calibration includes direct Done as missing actual, not an explicit zero", ctx do
    parent = requirement(ctx, %{title: "Completed parent"})
    direct = requirement(ctx, %{title: "No timed interval", parent_id: parent.id})
    reported = requirement(ctx, %{title: "Explicit zero", parent_id: parent.id})
    zero_budget = requirement(ctx, %{title: "No budget", parent_id: parent.id})
    cancelled = requirement(ctx, %{title: "Cancelled leaf", parent_id: parent.id})

    for {r, expected} <- [{direct, 15}, {reported, 15}, {zero_budget, 0}, {cancelled, 15}] do
      assert {:ok, _} = Estimates.replace(r.id, group(expected, expected, expected, 3))
      retime(hd(Lifecycle.entries(r.id)), 0)
    end

    step(ctx.reviewer, parent, :done, 60)
    step(ctx.reviewer, direct, :done, 60)
    step(ctx.reviewer, cancelled, :cancelled, 60)

    for r <- [reported, zero_budget] do
      step(ctx.reviewer, r, :in_progress, 0)
      step(ctx.reviewer, r, :done, 60, 0)
    end

    assert %{
             overall: %{
               total: 3,
               comparable: 1,
               missing_actual: 1,
               actual_minutes: +0.0,
               expected_minutes: 15,
               zero_baseline: 1
             }
           } =
             Calibration.report(%{
               from: ~D[2026-01-01],
               to: ~D[2026-01-01],
               label_ids: [],
               label_match: :any,
               split_on: nil
             })
  end

  test "shape is checked before idempotent replay and receipts never resettle time", ctx do
    r = requirement(ctx, %{title: "Replay"})

    assert {:error, :validation_error, %{"status" => [_]}} =
             RintoPMO.Factory.update_requirement(r, %{"status" => "in_progress"})

    retime(hd(Lifecycle.entries(r.id)), 0)
    step(ctx.owner, r, :in_design, 0)

    command = fresh(r, :todo, 25)

    assert {:ok, %{reported_minutes: 25} = receipt} =
             Lifecycle.transition(r.id, ctx.owner, :rest, command)

    assert {:ok, _} = Lifecycle.transition(r.id, ctx.owner, :rest, fresh(r, :done))
    {:ok, before} = Tracking.status_log(r.id)
    assert {:ok, ^receipt} = Lifecycle.transition(r.id, ctx.owner, :rest, command)

    for {attrs, field} <-
          [
            {Map.put(command, "review_evidence", %{}), :base},
            {Map.put(command, "extra", true), :base},
            {Map.put(command, "to_status", "completed"), :to_status},
            {Map.put(command, "to_status", "failed"), :to_status}
          ] ++
            for(
              value <- [nil, -1, 2_147_483_648, 2.5, "0"],
              do: {Map.put(command, "minutes", value), :minutes}
            ) do
      assert {:error, :validation_error, %{^field => [_]}} =
               Lifecycle.transition(r.id, ctx.owner, :rest, attrs)
    end

    for changed <- [
          Map.put(command, "to_status", "cancelled"),
          Map.put(command, "minutes", 0),
          Map.delete(command, "minutes"),
          Map.put(command, "expected_sequence", 1)
        ] do
      assert {:error, :request_id_conflict} =
               Lifecycle.transition(r.id, ctx.owner, :rest, changed)
    end

    assert {:error, :request_id_conflict} =
             Lifecycle.transition(r.id, ctx.reviewer, :mcp, command)

    assert {:error, :requirement_version_conflict} =
             Lifecycle.transition(
               r.id,
               ctx.owner,
               :rest,
               Map.put(command, "command_id", Ecto.UUID.generate())
             )

    assert {:ok, after_replay} = Tracking.status_log(r.id)

    assert Map.take(after_replay, [:status_sequence, :entries, :effective_minutes]) ==
             Map.take(before, [:status_sequence, :entries, :effective_minutes])

    assert after_replay.effective_minutes == 25.0
  end

  test "estimate writes reject incomplete and invalid groups and metadata edits keep the value",
       ctx do
    r = requirement(ctx, %{title: "Original"})
    assert {:ok, %{estimate: nil}} = Tracking.summary(r.id)
    attrs = group(30, 60, 120, 5, 1)
    assert {:ok, %{complexity: 1} = estimate} = Estimates.replace(r.id, attrs)
    assert Estimates.current(Repo.get!(Requirement, r.id)) == estimate

    changed = Map.put(attrs, "likely", 70)

    for invalid <- [
          Map.delete(changed, "complexity"),
          Map.put(changed, "complexity", nil),
          Map.put(changed, "complexity", 0),
          Map.put(changed, "complexity", 6),
          Map.put(changed, "complexity", "2"),
          Map.put(changed, "complexity", 2.0),
          Map.delete(attrs, "difficulty"),
          Map.put(attrs, "likely", nil),
          Map.put(attrs, "likely", 10),
          Map.put(attrs, "optimistic", -1),
          Map.put(attrs, "difficulty", 4),
          Map.put(attrs, "expected", 70),
          Map.put(attrs, "likely", "60"),
          Map.put(attrs, "pessimistic", 2_147_483_648)
        ] do
      assert {:error, :invalid_requirement_estimate} = Estimates.replace(r.id, invalid)
      assert {:ok, %{estimate: ^estimate}} = Tracking.summary(r.id)
    end

    assert {:ok, _} =
             RintoPMO.Factory.update_requirement(r, %{title: "Renamed", description: "Edited"})

    assert {:ok, %{estimate: ^estimate}} = Tracking.summary(r.id)
    assert [%{sequence: 1}] = Lifecycle.entries(r.id)

    assert {:ok, %{expected: 0, complexity: 5}} =
             Estimates.replace(r.id, group(0, 0, 0, 1, 5))

    assert Enum.sort(Repo.all(from r in Receipt, select: r.type)) ==
             ["requirement.created", "requirement.updated"]
  end

  test "database rejects missing, orphaned and out-of-range stored complexity", ctx do
    unestimated = requirement(ctx, %{title: "Unestimated"})
    estimated = requirement(ctx, %{title: "Estimated"})
    assert {:ok, estimate} = Estimates.replace(estimated.id, group(30, 60, 120, 5, 3))

    for {r, c} <- [{unestimated, 3}, {estimated, nil}, {estimated, 6}] do
      assert {:error,
              %Postgrex.Error{
                postgres: %{
                  code: :check_violation,
                  constraint: "requirements_estimate_complexity_check"
                }
              }} =
               Repo.query(
                 "UPDATE requirements SET estimate_complexity = $1 WHERE id = $2",
                 [c, Ecto.UUID.dump!(r.id)],
                 mode: :savepoint
               )
    end

    assert Estimates.current(Repo.get!(Requirement, unestimated.id)) == nil
    assert Estimates.current(Repo.get!(Requirement, estimated.id)) == estimate
  end

  test "nested rollups round after summing, count missing leaves and never complete parents",
       ctx do
    p = requirement(ctx, %{title: "Parent"})
    assert {:ok, _} = Estimates.replace(p.id, group(999, 999, 999, 21))
    a = requirement(ctx, %{title: "A", parent_id: p.id})
    b = requirement(ctx, %{title: "B", parent_id: p.id})
    c = requirement(ctx, %{title: "C", parent_id: b.id})

    assert %{estimate_optimistic: nil, estimate_complexity: nil} =
             Repo.get!(Requirement, p.id)

    assert {:error, :requirement_not_leaf} = Estimates.replace(p.id, group(0, 0, 0, 1))

    assert {:ok, %{kind: :aggregate, total_leaves: 2, missing_estimates: 2, estimate: nil}} =
             Tracking.summary(p.id)

    assert {:ok, %{expected: 1}} = Estimates.replace(a.id, group(0, 0, 3, 3))

    assert {:ok,
            %{
              missing_estimates: 1,
              estimate: %{optimistic: 0, likely: 0, pessimistic: 3, expected: 1}
            }} =
             Tracking.summary(p.id)

    assert {:ok, %{expected: 2}} = Estimates.replace(c.id, group(0, 1, 5, 5))

    assert {:ok, %{total_leaves: 1, missing_estimates: 0, estimate: %{expected: 2}}} =
             Tracking.summary(b.id)

    assert {:ok, %{total_leaves: 2, missing_estimates: 0, estimate: rolled}} =
             Tracking.summary(p.id)

    assert rolled == %{optimistic: 0, likely: 1, pessimistic: 8, expected: 2}

    child_entries = Lifecycle.entries(a.id)

    assert {:ok, %{to_status: :done, leaf_at_transition: false}} =
             Lifecycle.transition(p.id, ctx.reviewer, :mcp, fresh(p, :done))

    assert Lifecycle.entries(a.id) == child_entries

    assert {:error, changeset} =
             RintoPMO.Factory.create_requirement_fixture(%{title: "Blocked", parent_id: b.id})

    assert errors_on(changeset).parent_id
    assert {:error, _} = Requirements.archive_requirement(p)
    parent_entries = Lifecycle.entries(p.id)

    step(ctx.owner, a, :done, 0)
    step(ctx.owner, c, :done, 0)
    assert {:ok, %{completed_leaves: 2, estimate: ^rolled}} = Tracking.summary(p.id)
    assert Lifecycle.entries(p.id) == parent_entries

    step(ctx.reviewer, p, :todo, 10)

    assert {:ok, _} =
             RintoPMO.Factory.create_requirement_fixture(%{
               title: "Child after reopen",
               parent_id: b.id
             })
  end

  test "terminal unarchived metadata stays editable; archive locks edits and transitions", ctx do
    for status <- [:done, :cancelled] do
      r = requirement(ctx, %{title: "Before"})
      step(ctx.owner, r, status, 0)

      assert {:ok, %{title: "After", description: "Updated", priority: 4}} =
               RintoPMO.Factory.update_requirement(r, %{
                 title: "After",
                 description: "Updated",
                 priority: 4
               })

      assert {:ok, _} = Requirements.archive_requirement(r)

      assert {:error, :validation_error, %{status: [_]}} =
               RintoPMO.Factory.update_requirement(r, %{title: "Read only"})

      assert {:error, :requirement_read_only} =
               Lifecycle.transition(r.id, ctx.owner, :rest, fresh(r, :backlog))

      assert {:ok, %{status: ^status, entries: [_, _]}} = Tracking.status_log(r.id)
    end
  end

  test "outbound catalog and persisted hierarchy for root, intermediate, child and rollback",
       ctx do
    assert %{source: "pmo", type: @type_name} in Routing.events()
    p = requirement(ctx, %{title: "Parent"})
    root_entry = step(ctx.owner, p, :in_design, 0)
    b = requirement(ctx, %{title: "Branch", parent_id: p.id})
    c = requirement(ctx, %{title: "Child", parent_id: b.id})
    middle_entry = step(ctx.owner, b, :in_design, 0)
    child_entry = step(ctx.owner, c, :in_design, 0)
    rollback_entry = step(ctx.owner, c, :backlog, 2)

    for {event, parent, leaf} <- [
          {root_entry, nil, true},
          {middle_entry, p.id, false},
          {child_entry, b.id, true},
          {rollback_entry, b.id, true}
        ] do
      saved = receipt(event)

      assert saved.payload == %{
               "requirement_id" => event.requirement_id,
               "parent_id" => parent,
               "is_leaf" => leaf,
               "from_status" => to_string(event.from_status),
               "to_status" => to_string(event.to_status),
               "sequence" => event.sequence,
               "reported_minutes" => event.reported_minutes,
               "occurred_at" => DateTime.to_iso8601(event.occurred_at)
             }

      assert :ok = ProcessEvent.perform(Repo.get!(Oban.Job, saved.job_id))
    end

    refute Repo.exists?(RintoPMO.EventBus.Delivery)
    assert {:error, _} = Requirements.archive_requirement(c)
    step(ctx.owner, c, :cancelled, 2)
    assert {:ok, _} = Requirements.archive_requirement(c)

    assert {:error, :requirement_read_only} =
             Lifecycle.transition(c.id, ctx.owner, :rest, fresh(c, :in_design))
  end

  defp requirement(ctx, attrs) do
    {:ok, r} = RintoPMO.Factory.create_requirement_fixture(attrs, ctx.owner.id, :rest)
    r
  end

  defp group(o, l, p, d, c \\ 2),
    do: %{
      "optimistic" => o,
      "likely" => l,
      "pessimistic" => p,
      "difficulty" => d,
      "complexity" => c
    }

  defp step(actor, r, status, minute, minutes \\ nil) do
    assert {:ok, entry} = Lifecycle.transition(r.id, actor, :rest, fresh(r, status, minutes))
    retime(entry, minute)
    entry
  end

  # Deterministic fixture clock: production only uses server time. Keep the
  # immutable outbox for the original command; only the log clock is scripted.
  defp retime(entry, minute) do
    Repo.get!(StatusEntry, entry.id)
    |> Ecto.Changeset.change(occurred_at: at(minute))
    |> Repo.update!()
  end

  defp at(minute), do: DateTime.add(@base, minute, :minute)

  defp fresh(r, status, minutes \\ nil) do
    command = %{
      "command_id" => Ecto.UUID.generate(),
      "expected_sequence" => Repo.reload!(r).status_sequence,
      "to_status" => to_string(status)
    }

    if is_nil(minutes), do: command, else: Map.put(command, "minutes", minutes)
  end

  defp receipt(entry), do: Repo.get_by!(Receipt, event_id: entry.id, type: @type_name)
end
