defmodule RintoPMO.RequirementLifecycleTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.EventBus.{ProcessEvent, Receipt, Routing}
  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Requirement, StatusEntry, Tracking}

  @type_name "requirement.status_changed"
  @base ~U[2026-01-01 07:00:00.000000Z]

  setup do
    %{
      project: insert(:project),
      owner: insert(:human_profile),
      reviewer: insert(:multica_agent),
      estimator: insert(:multica_agent)
    }
  end

  test "section 6: 135 total, 120 from initial, 60 from reestimate, with immutable pairing",
       ctx do
    r = requirement(ctx, %{title: "Export", description: "Export and verify the CSV"})
    retime(hd(Lifecycle.entries(r.id)), 0)
    step(ctx.owner, r, :analyzing, 0)
    step(ctx.owner, r, :waiting_execution, 15)

    initial = estimate(ctx, r, "initial", 90)
    assert initial.effective_seconds_at_cutoff == 900
    assert initial.result["skill_version"] == "estimator/v1"
    assert initial.input["description"] == "Export and verify the CSV"

    step(ctx.owner, r, :executing, 15)
    step(ctx.reviewer, r, :waiting_acceptance, 75, review())
    reestimate = estimate(ctx, r, "reestimate", 70, "estimator/v2")
    assert reestimate.effective_seconds_at_cutoff == 4500

    step(ctx.owner, r, :accepting, 1500)
    step(ctx.owner, r, :executing, 1520)
    step(ctx.reviewer, r, :waiting_acceptance, 1550, review())
    step(ctx.owner, r, :accepting, 1550)
    completed = step(ctx.owner, r, :completed, 1560)

    assert {:ok, %{effective_minutes: 135.0, entries: entries}} = Tracking.status_log(r.id)
    assert Enum.map(entries, & &1.sequence) == Enum.to_list(1..10)
    assert Enum.count(entries, &(&1.to_status == :executing)) == 2

    assert {:ok, %{snapshots: [first, second], calibration: calibration} = history} =
             Tracking.history(r.id)

    assert first.snapshot == initial
    assert second.snapshot == reestimate

    assert first.comparison == %{
             state: :comparable,
             completion_sequence: completed.sequence,
             actual_minutes: 120.0,
             error_minutes: -30.0
           }

    assert second.comparison.actual_minutes == 60.0
    assert second.comparison.error_minutes == 10.0

    assert [
             %{sample_count: 1, mean_absolute_error_minutes: 30.0},
             %{sample_count: 1, mean_absolute_error_minutes: 10.0}
           ] = calibration

    step(ctx.owner, r, :waiting_execution, 1600)
    assert {:ok, %{current_estimate: nil, remaining_minutes: nil}} = Tracking.summary(r.id)
    step(ctx.owner, r, :executing, 1700)
    step(ctx.reviewer, r, :waiting_acceptance, 1710, review())
    step(ctx.owner, r, :accepting, 1720)
    step(ctx.owner, r, :completed, 1725)
    assert {:ok, %{effective_minutes: 150.0}} = Tracking.status_log(r.id)
    assert {:ok, ^history} = Tracking.history(r.id)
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
    refute Repo.exists?(Receipt)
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

    assert Repo.aggregate(Receipt, :count) == 1
    assert Repo.aggregate(Oban.Job, :count) == 1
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

  test "only explicit estimate requests; a scope change preserves history and blocks stale activation",
       ctx do
    r = requirement(ctx, %{title: "Original"})

    assert {:error, :invalid_requirement_estimate} =
             Estimates.request(r.id, ctx.owner, estimate_command(r, "initial"))

    advance(ctx.owner, r, [:analyzing, :waiting_execution])
    req_attrs = estimate_command(r, "initial")

    assert {:error, :requirement_actor_forbidden} =
             Estimates.request(r.id, ctx.estimator, req_attrs)

    assert {:ok, request} = Estimates.request(r.id, ctx.owner, req_attrs)
    assert {:ok, ^request} = Estimates.request(r.id, ctx.owner, req_attrs)

    assert {:error, :requirement_actor_forbidden} =
             Estimates.resolve(r.id, request.id, ctx.owner, result(request, 60))

    assert {:ok, %{state: :failed, result: nil}} =
             Estimates.resolve(r.id, request.id, ctx.estimator, %{
               "state" => "succeeded",
               "result" => %{},
               "attempt" => 1
             })

    assert {:ok, %{current_estimate: nil, latest_request: %{state: :failed}}} =
             Tracking.summary(r.id)

    assert {:ok, retry} = Estimates.retry(r.id, request.id, ctx.owner, %{"expected_attempt" => 1})
    assert retry.attempt == 2
    assert retry.cutoff_at == request.cutoff_at
    assert retry.input == request.input

    assert {:error, :requirement_version_conflict} =
             Estimates.resolve(r.id, request.id, ctx.estimator, result(request, 60))

    advance(ctx.owner, r, [:analyzing])
    assert {:ok, updated} = Requirements.update_requirement(r, %{description: "Changed scope"})
    assert updated.scope_revision > request.scope_revision
    advance(ctx.owner, r, [:waiting_execution])
    assert {:ok, snapshot} = Estimates.resolve(r.id, request.id, ctx.estimator, result(retry, 60))

    assert {:ok, ^snapshot} =
             Estimates.resolve(r.id, request.id, ctx.estimator, result(retry, 60))

    assert snapshot.input == request.input
    refute snapshot.current_at_submission
    assert {:ok, %{current_estimate: nil, remaining_minutes: nil}} = Tracking.summary(r.id)

    assert {:error, :invalid_requirement_estimate} =
             Estimates.request(r.id, ctx.owner, estimate_command(r, "initial"))

    advance(ctx.owner, r, [:executing])

    assert {:ok, _} =
             Lifecycle.transition(
               r.id,
               ctx.reviewer,
               :mcp,
               fresh(r, :waiting_acceptance, review())
             )

    advance(ctx.owner, r, [:accepting, :completed])

    assert {:ok,
            %{
              snapshots: [
                %{
                  snapshot: ^snapshot,
                  comparison: %{state: :incomparable, reason: :scope_changed}
                }
              ],
              calibration: []
            }} =
             Tracking.history(r.id)
  end

  test "nested rollups count each active leaf, preserve former leaf history and do not complete parents",
       ctx do
    p = requirement(ctx, %{title: "Parent"})
    advance(ctx.owner, p, [:analyzing, :waiting_execution])
    old = estimate(ctx, p, "initial", 999)
    a = requirement(ctx, %{title: "A", parent_id: p.id})
    b = requirement(ctx, %{title: "B", parent_id: p.id})
    c = requirement(ctx, %{title: "C", parent_id: b.id})

    assert {:error, :requirement_not_leaf} =
             Estimates.request(p.id, ctx.owner, estimate_command(p, "reestimate"))

    for r <- [a, c], do: advance(ctx.owner, r, [:analyzing, :waiting_execution])
    estimate(ctx, a, "initial", 60)

    assert {:ok,
            %{kind: :aggregate, total_leaves: 2, missing_estimates: 1, remaining_minutes: 60.0}} =
             Tracking.summary(p.id)

    estimate(ctx, c, "initial", 90)

    assert {:ok,
            %{kind: :aggregate, total_leaves: 1, remaining_minutes: 90.0, missing_estimates: 0}} =
             Tracking.summary(b.id)

    assert {:ok,
            %{kind: :aggregate, total_leaves: 2, remaining_minutes: 150.0, missing_estimates: 0}} =
             Tracking.summary(p.id)

    assert {:ok, %{snapshots: [%{snapshot: ^old}]}} = Tracking.history(p.id)

    advance(ctx.owner, p, [:executing, :waiting_acceptance, :accepting])

    assert {:error, :requirement_open_descendants} =
             Lifecycle.transition(p.id, ctx.owner, :rest, fresh(p, :completed))

    parent_entries = Lifecycle.entries(p.id)

    for r <- [a, c] do
      advance(ctx.owner, r, [:executing])

      assert {:ok, _} =
               Lifecycle.transition(
                 r.id,
                 ctx.reviewer,
                 :mcp,
                 fresh(r, :waiting_acceptance, review())
               )

      advance(ctx.owner, r, [:accepting, :completed])
    end

    assert {:ok, %{completed_leaves: 2, remaining_minutes: 0}} = Tracking.summary(p.id)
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
    {:ok, r} = Requirements.create_requirement(ctx.project, attrs, ctx.owner.id, :rest)
    r
  end

  defp estimate(ctx, r, kind, minutes, version \\ "estimator/v1") do
    assert {:ok, request} = Estimates.request(r.id, ctx.owner, estimate_command(r, kind))

    assert {:ok, snapshot} =
             Estimates.resolve(r.id, request.id, ctx.estimator, result(request, minutes, version))

    assert snapshot.state == :succeeded
    snapshot
  end

  defp estimate_command(r, kind) do
    current = Repo.get!(Requirement, r.id)

    %{
      "request_id" => Ecto.UUID.generate(),
      "kind" => kind,
      "expected_sequence" => current.status_sequence,
      "expected_scope_revision" => current.scope_revision
    }
  end

  defp result(request, minutes, version \\ "estimator/v1") do
    %{
      "attempt" => request.attempt,
      "state" => "succeeded",
      "result" => %{
        "estimated_minutes" => minutes,
        "difficulty" => "moderate",
        "rationale" => "Scope and verification effort",
        "uncertainty" => "Cold start: no comparable references",
        "skill_version" => version,
        "reference_snapshot_ids" => []
      }
    }
  end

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
