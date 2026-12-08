defmodule RintoPMO.RequirementLifecycleTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.EventBus.{ProcessEvent, Receipt, Routing}
  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Requirement, StatusEntry, Tracking}

  @type_name "requirement.status_changed"
  @base ~U[2026-01-01 07:00:00.000000Z]

  setup do
    %{
      owner: insert(:human_profile),
      reviewer: insert(:multica_agent)
    }
  end

  test "rework still totals 135 minutes and replacing estimates adds no status events", ctx do
    r = requirement(ctx, %{title: "Export", description: "Export and verify the CSV"})
    retime(hd(Lifecycle.entries(r.id)), 0)
    step(ctx.owner, r, :analyzing, 0)
    step(ctx.owner, r, :waiting_execution, 15)

    assert {:ok, %{expected: 33}} = Estimates.replace(r.id, group(15, 30, 60, 3))
    assert Repo.aggregate(Receipt, :count) == 3

    step(ctx.owner, r, :executing, 15)
    step(ctx.reviewer, r, :waiting_acceptance, 75, review())
    assert {:ok, estimate} = Estimates.replace(r.id, group(30, 60, 120, 5, 4))

    assert %{
             optimistic: 30,
             likely: 60,
             pessimistic: 120,
             expected: 65,
             difficulty: 5,
             complexity: 4
           } = estimate

    assert Repo.aggregate(Receipt, :count) == 5

    step(ctx.owner, r, :accepting, 1500)
    step(ctx.owner, r, :executing, 1520)
    step(ctx.reviewer, r, :waiting_acceptance, 1550, review())
    step(ctx.owner, r, :accepting, 1550)
    step(ctx.owner, r, :completed, 1560)

    assert {:ok, %{effective_minutes: 135.0, entries: entries}} = Tracking.status_log(r.id)
    assert Enum.map(entries, & &1.sequence) == Enum.to_list(1..10)
    assert Enum.count(entries, &(&1.to_status == :executing)) == 2
    assert {:ok, %{estimate: ^estimate}} = Tracking.summary(r.id)
    refute Repo.exists?(RintoPMO.Tasks.Task)

    step(ctx.owner, r, :waiting_execution, 1600)
    assert {:ok, %{estimate: ^estimate}} = Tracking.summary(r.id)
    step(ctx.owner, r, :executing, 1700)
    step(ctx.reviewer, r, :waiting_acceptance, 1710, review())
    step(ctx.owner, r, :accepting, 1720)
    step(ctx.owner, r, :completed, 1725)
    assert {:ok, %{effective_minutes: 150.0}} = Tracking.status_log(r.id)
  end

  test "the whole-duration estimate is unchanged at completion and archive while actuals accrue",
       ctx do
    parent = requirement(ctx, %{title: "Parent"})
    r = requirement(ctx, %{title: "Analyzed leaf", parent_id: parent.id})
    requirement(ctx, %{title: "Unestimated open leaf", parent_id: parent.id})

    step(ctx.owner, r, :analyzing, 0)
    step(ctx.owner, r, :waiting_execution, 15)
    assert {:ok, %{effective_minutes: 15.0, estimate: nil}} = Tracking.summary(r.id)

    group = group(30, 60, 120, 5)
    assert {:ok, estimate} = Estimates.replace(r.id, group)

    assert estimate == %{
             optimistic: 30,
             likely: 60,
             pessimistic: 120,
             difficulty: 5,
             complexity: 2,
             expected: 65
           }

    assert {:ok, %{effective_minutes: 15.0, estimate: ^estimate}} = Tracking.summary(r.id)
    assert {:ok, %{missing_estimates: 1, estimate: %{expected: 65}}} = Tracking.summary(parent.id)

    step(ctx.owner, r, :executing, 35)
    step(ctx.reviewer, r, :waiting_acceptance, 95, review())
    step(ctx.owner, r, :accepting, 1500)
    step(ctx.owner, r, :completed, 1520)

    assert {:ok, %{effective_minutes: 95.0, estimate: ^estimate}} = Tracking.summary(r.id)
    assert {:ok, %{effective_minutes: 95.0, status: :completed}} = Tracking.status_log(r.id)

    assert {:ok,
            %{
              completed_leaves: 1,
              missing_estimates: 1,
              estimate: %{expected: 65},
              effective_minutes: 95.0
            }} =
             Tracking.summary(parent.id)

    assert {:ok, _} = Requirements.archive_requirement(r)
    assert {:ok, %{effective_minutes: 95.0, estimate: ^estimate}} = Tracking.summary(r.id)
  end

  test "cancelled leaves retain an estimate if present, without contributing to the parent",
       ctx do
    parent = requirement(ctx, %{title: "Parent"})
    r = requirement(ctx, %{title: "Estimated", parent_id: parent.id})
    other = requirement(ctx, %{title: "Unestimated", parent_id: parent.id})
    assert {:ok, estimate} = Estimates.replace(r.id, group(0, 0, 0, 1))

    step(ctx.owner, r, :cancelled, 0)
    step(ctx.owner, other, :cancelled, 0)
    assert {:ok, %{estimate: ^estimate}} = Tracking.summary(r.id)
    assert {:ok, %{estimate: nil}} = Tracking.summary(other.id)

    assert {:ok, %{cancelled_leaves: 2, missing_estimates: 0, estimate: %{expected: 0}}} =
             Tracking.summary(parent.id)
  end

  test "queued rework and an open interval count only effective processing time", ctx do
    r = requirement(ctx, %{title: "Queue"})
    step(ctx.owner, r, :analyzing, 0)
    step(ctx.owner, r, :waiting_execution, 15)
    step(ctx.owner, r, :executing, 50)
    step(ctx.reviewer, r, :waiting_acceptance, 65, review())
    step(ctx.owner, r, :accepting, 75)
    step(ctx.owner, r, :waiting_execution, 95)
    assert {:ok, %{effective_minutes: 50.0}} = Tracking.status_log(r.id)
    step(ctx.owner, r, :executing, 120)
    assert {:ok, log} = Tracking.status_log(r.id)

    assert log.effective_minutes ==
             50 + DateTime.diff(log.as_of, at(120), :microsecond) / 60_000_000
  end

  test "same command replays even after rework; stale or rolled-back commands emit no events",
       ctx do
    r = requirement(ctx, %{title: "Review gating"})
    assert [%{from_status: nil, sequence: 1, actor_id: owner_id}] = Lifecycle.entries(r.id)
    assert owner_id == ctx.owner.id
    assert [%Receipt{type: "requirement.created"}] = Repo.all(Receipt)
    assert {:error, changeset} = Requirements.update_requirement(r, %{"status" => "executing"})
    assert errors_on(changeset).status

    analysis = command(r, :analyzing)
    assert {:ok, first} = Lifecycle.transition(r.id, ctx.owner, :rest, analysis)
    assert {:ok, ^first} = Lifecycle.transition(r.id, ctx.owner, :rest, analysis)

    assert {:error, :request_id_conflict} =
             Lifecycle.transition(r.id, ctx.owner, :rest, %{analysis | "to_status" => "cancelled"})

    assert {:error, :requirement_version_conflict} =
             Lifecycle.transition(r.id, ctx.owner, :rest, command(r, :cancelled))

    assert {:error, :force_rollback} =
             Repo.transact(fn ->
               assert {:ok, _} =
                        Lifecycle.transition(r.id, ctx.owner, :rest, fresh(r, :waiting_execution))

               {:error, :force_rollback}
             end)

    assert Enum.sort(Repo.all(from r in Receipt, select: r.type)) == [
             "requirement.created",
             @type_name
           ]

    assert Repo.aggregate(Oban.Job, :count) == 2
    assert length(Lifecycle.entries(r.id)) == 2

    advance(ctx.owner, r, [:waiting_execution, :executing])
    pass = fresh(r, :waiting_acceptance, review())

    assert {:error, :requirement_review_evidence} =
             Lifecycle.transition(r.id, ctx.reviewer, :mcp, fresh(r, :waiting_acceptance))

    assert {:ok, logged} = Lifecycle.transition(r.id, ctx.reviewer, :mcp, pass)
    assert logged.actor_id == ctx.reviewer.id
    assert logged.source == "multica_review_pass"
    advance(ctx.owner, r, [:accepting, :executing])
    assert {:ok, ^logged} = Lifecycle.transition(r.id, ctx.reviewer, :mcp, pass)

    assert {:error, :requirement_version_conflict} =
             Lifecycle.transition(r.id, ctx.reviewer, :mcp, %{
               pass
               | "command_id" => Ecto.UUID.generate()
             })

    assert Repo.get!(Requirement, r.id).status == :executing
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
             Requirements.update_requirement(r, %{title: "Renamed", description: "Edited"})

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
    advance(ctx.owner, p, [:analyzing, :waiting_execution])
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

    advance(ctx.owner, p, [:executing, :waiting_acceptance, :accepting])

    assert {:error, :requirement_open_descendants} =
             Lifecycle.transition(p.id, ctx.owner, :rest, fresh(p, :completed))

    parent_entries = Lifecycle.entries(p.id)

    for r <- [a, c] do
      advance(ctx.owner, r, [:analyzing, :waiting_execution, :executing])

      assert {:ok, _} =
               Lifecycle.transition(
                 r.id,
                 ctx.reviewer,
                 :mcp,
                 fresh(r, :waiting_acceptance, review())
               )

      advance(ctx.owner, r, [:accepting, :completed])
    end

    assert {:ok, %{completed_leaves: 2, estimate: ^rolled}} = Tracking.summary(p.id)
    assert Lifecycle.entries(p.id) == parent_entries
    assert Repo.get!(Requirement, p.id).status == :accepting

    advance(ctx.owner, b, [
      :analyzing,
      :waiting_execution,
      :executing,
      :waiting_acceptance,
      :accepting,
      :completed
    ])

    assert {:error, :requirement_actor_forbidden} =
             Lifecycle.transition(p.id, ctx.reviewer, :mcp, fresh(p, :completed))

    advance(ctx.owner, p, [:completed])
    assert length(Lifecycle.entries(p.id)) == length(parent_entries) + 1
    assert receipt(List.last(Lifecycle.entries(p.id))).payload["is_leaf"] == false
  end

  test "outbound catalog and persisted hierarchy for root, intermediate, child and rollback",
       ctx do
    assert %{source: "pmo", type: @type_name} in Routing.events()
    p = requirement(ctx, %{title: "Parent"})
    root_entry = step(ctx.owner, p, :analyzing, 0)
    b = requirement(ctx, %{title: "Branch", parent_id: p.id})
    c = requirement(ctx, %{title: "Child", parent_id: b.id})
    middle_entry = step(ctx.owner, b, :analyzing, 0)
    child_entry = step(ctx.owner, c, :analyzing, 0)
    rollback_entry = step(ctx.owner, c, :waiting_analysis, 2)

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
               "occurred_at" => DateTime.to_iso8601(event.occurred_at)
             }

      assert :ok = ProcessEvent.perform(Repo.get!(Oban.Job, saved.job_id))
    end

    refute Repo.exists?(RintoPMO.EventBus.Delivery)
    assert {:error, _} = Requirements.archive_requirement(c)
    advance(ctx.owner, c, [:cancelled])
    assert {:ok, _} = Requirements.archive_requirement(c)

    assert {:error, :requirement_read_only} =
             Lifecycle.transition(c.id, ctx.owner, :rest, fresh(c, :analyzing))
  end

  defp requirement(ctx, attrs) do
    {:ok, r} = Requirements.create_requirement(attrs, ctx.owner.id, :rest)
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

  defp advance(actor, r, phases) do
    Enum.each(phases, fn phase ->
      assert {:ok, _} = Lifecycle.transition(r.id, actor, :rest, fresh(r, phase))
    end)
  end

  defp step(actor, r, status, minute, evidence \\ nil) do
    assert {:ok, entry} = Lifecycle.transition(r.id, actor, :rest, fresh(r, status, evidence))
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

  defp review,
    do: %{
      "issue_id" => Ecto.UUID.generate(),
      "evidence" => "Whole-item pass; tested build 42 against the acceptance criteria."
    }

  defp fresh(r, status, evidence \\ nil),
    do: command(Repo.get!(Requirement, r.id), status, evidence)

  defp command(r, status, evidence \\ nil) do
    %{
      "command_id" => Ecto.UUID.generate(),
      "expected_sequence" => r.status_sequence,
      "to_status" => to_string(status),
      "review_evidence" => evidence
    }
  end

  defp receipt(entry), do: Repo.get_by!(Receipt, event_id: entry.id, type: @type_name)
end
