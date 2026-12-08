Code.require_file("adapter.exs", __DIR__)

defmodule FactAutopilot.RoundTripTest do
  use RintoPMO.DataCase, async: false

  alias FactAutopilot.Adapter
  alias RintoPMO.EventBus.{Deliver, Delivery, ProcessEvent, Receipt, Routing, Targets}
  alias RintoPMO.Knowledge.{Facts, Labels}

  setup do
    origin = System.fetch_env!("FACT_TEST_ORIGIN")
    %URI{scheme: "http", host: "127.0.0.1"} = URI.parse(origin)

    targets =
      for role <- ~w(review explore), into: %{} do
        {:ok, target} =
          Targets.register(%{
            "channel" => "webhook",
            "name" => role,
            "destination_url" => origin <> "/" <> role
          })

        {role, target.id}
      end

    {:ok, _} =
      Routing.create(%{
        "name" => "Fact integration",
        "enabled" => true,
        "events" =>
          ~w(fact.revision_proposed fact.revision_decided fact.updated fact.exploration_requested),
        "target_ids" => Map.values(targets)
      })

    %{targets: targets, reviewer: audit(), researcher: audit()}
  end

  test "actual PMO deliveries dispatch research, then a single separate review", ctx do
    {id, first} = register(ctx)
    initial = deliver(id, "created", ctx)

    assert %{"review" => %{"status" => "accepted"}, "explore" => %{"status" => "ignored"}} =
             initial

    {request, run} = request_run(id, first, ctx)
    {:ok, job} = Adapter.assignment(run)

    assert %{"fact_id" => ^id, "revision_id" => ^first, "exploration_request_id" => ^request} =
             job

    assert {:error, :unknown_occurrence} =
             Adapter.assignment(put_in(run, ["eventPayload", "payload", "question"], "replaced"))

    assert {:error, :not_an_exploration} = Adapter.assignment(initial["review"]["trigger"])

    # The reviewer need not wait for the investigation. No report on source failure.
    assert {:ok, _} = confirm(id, first, nil, ctx)
    assert_ignored(deliver(id, "confirmed", ctx))
    assert {_, 1} = research(job, [], "missing-source")
    refute File.exists?(path("missing-source.report"))
    assert {:ok, []} = Facts.list_candidates()
    report = investigate(job)

    assert {:error, :report_target_mismatch} =
             Adapter.submit(run, %{report | "revision_id" => id}, ctx.researcher)

    assert {:ok, %{"revision_id" => second} = reply} = Adapter.submit(run, report, ctx.researcher)
    assert second != first
    assert {:ok, ^reply} = Adapter.submit(run, report, ctx.researcher)

    assert {:error, :request_id_conflict} =
             Adapter.submit(run, %{report | "evidence" => "changed"}, ctx.researcher)

    assert {:ok, %{revision_id: ^first}} = Facts.show(%{id: id})
    evidence = report["evidence"]

    assert {:ok, [%{revision_id: ^second, base_revision_id: ^first, evidence: ^evidence}]} =
             Facts.list_candidates()

    review = deliver(id, "corrected", ctx)

    assert %{
             "review" => %{"status" => "duplicate", "trigger" => card},
             "explore" => %{"status" => "ignored"}
           } = review

    assert %{
             "event" => "fact.revision_proposed",
             "eventPayload" => %{
               "event_id" => _,
               "type" => "fact.revision_proposed",
               "payload" => %{
                 "change" => "corrected",
                 "revision_id" => ^second,
                 "exploration_request_id" => ^request
               }
             }
           } = card

    assert {:ok, %{current_revision_id: ^first, reviewable: true}} = open(card)

    assert {:ok, %{classification: "current_confirmed", reviewable: false}} =
             open(initial["review"]["trigger"])

    {:ok, label} = Labels.create("sample", "verified")
    {:ok, _} = Labels.bind(:fact, id, {:id, label.id}, ctx.reviewer)
    assert_ignored(deliver(id, "label_bound", ctx))
    {:ok, _} = Facts.reject(%{id: id, revision_id: second}, ctx.reviewer)
    assert_ignored(deliver(id, "rejected", ctx))
    assert {:ok, %{classification: "rejected", reviewable: false}} = open(card)
    assert {:ok, %{revision_id: ^first}} = Facts.show(%{id: id})

    assert Repo.aggregate(
             from(r in Receipt, where: r.type == "fact.exploration_requested"),
             :count
           ) == 1
  end

  test "a late report remains available without reviving a displaced target", ctx do
    {id, base} = register(ctx)
    {:ok, _} = confirm(id, base, nil, ctx)

    {:ok, %{"revision_id" => b}} =
      Facts.propose(
        %{id: id, base_revision_id: base, evidence: "preliminary", request_id: "B"},
        ctx.researcher
      )

    {_request, run} = request_run(id, b, ctx)
    {:ok, job} = Adapter.assignment(run)
    report = investigate(job)

    {:ok, %{"revision_id" => newer}} =
      Facts.propose(
        %{id: id, base_revision_id: base, statement: "A prime", request_id: "new"},
        ctx.reviewer
      )

    # Deliver B after the later proposal. Opening the notification must use
    # live pointers, even though the event itself correctly identifies B as pending.
    deliver(id, "corrected", ctx, newer)
    card = deliver(id, "corrected", ctx, b)["review"]["trigger"]
    assert card["eventPayload"]["payload"]["pending_revision_id"] == b

    assert {:ok, %{classification: "superseded", pending_revision_id: ^newer, reviewable: false}} =
             open(card)

    assert {:error, {:fact_revision_conflict, _}} = confirm(id, b, base, ctx)

    assert {:error, {:fact_revision_conflict, %{pending_revision_id: ^newer}}} =
             Adapter.submit(run, report, ctx.researcher)

    assert {:ok, _} = confirm(id, newer, base, ctx)

    assert {:error, {:fact_revision_conflict, %{current_revision_id: ^newer}}} =
             Adapter.submit(run, report, ctx.researcher)

    assert {:ok, []} = Facts.list_candidates()

    assert {:ok, %{classification: "superseded", reviewable: false}} =
             Facts.approval(%{id: id, revision_id: b})

    assert ^report = read_report(job["exploration_request_id"])
  end

  defp audit, do: %{actor_id: insert(:multica_agent).id, channel: "mcp"}

  defp register(ctx) do
    {:ok, %{"fact_id" => id, "pending_revision_id" => rev}} =
      Facts.register(
        %{
          subject: "Fixture service",
          applies_to: "sample build 7",
          statement: "The service listens on port 8400.",
          request_id: "register"
        },
        ctx.reviewer
      )

    {id, rev}
  end

  defp confirm(id, rev, base, ctx),
    do:
      Facts.confirm(%{id: id, revision_id: rev, expected_current_revision_id: base}, ctx.reviewer)

  defp open(%{"eventPayload" => %{"payload" => p}}),
    do: Facts.approval(%{id: p["fact_id"], revision_id: p["revision_id"]})

  defp request_run(id, rev, ctx) do
    {:ok, %{"exploration_request_id" => request}} =
      Facts.request_exploration(
        %{
          id: id,
          revision_id: rev,
          question: "Which port did the sample observe?",
          request_id: "research"
        },
        ctx.reviewer
      )

    assert %{
             "review" => %{"status" => "ignored"},
             "explore" => %{"status" => "duplicate", "trigger" => run}
           } = deliver(id, "exploration_requested", ctx)

    {request, run}
  end

  defp investigate(job) do
    rows = File.read!(Path.join(__DIR__, "observations.json")) |> Jason.decode!()
    key = job["exploration_request_id"]
    assert {_, 0} = research(job, rows, key)
    report = read_report(key)
    assert report["evidence"] =~ "controlled observation #7"
    report
  end

  defp research(job, rows, key) do
    assignment = path(key <> ".job")
    observations = path(key <> ".observations")
    File.write!(assignment, Jason.encode!(job))
    File.write!(observations, Jason.encode!(rows))

    # The controlled investigator needs files, not the adapter's credential environment.
    System.cmd(
      "env",
      [
        "-i",
        System.find_executable("node"),
        Path.join(__DIR__, "research.mjs"),
        assignment,
        observations,
        path(key <> ".report")
      ],
      stderr_to_stdout: true
    )
  end

  defp read_report(key), do: path(key <> ".report") |> File.read!() |> Jason.decode!()
  defp path(name), do: Path.join(System.fetch_env!("FACT_TEST_DIR"), name)

  defp assert_ignored(views) do
    assert Enum.all?(Map.values(views), &match?(%{"status" => "ignored", "run_id" => ""}, &1))
  end

  defp deliver(id, change, ctx, revision \\ nil) do
    query =
      from(r in Receipt,
        where:
          fragment("?->>'fact_id' = ? AND ?->>'change' = ?", r.payload, ^id, r.payload, ^change)
      )

    query =
      if revision,
        do: where(query, [r], fragment("?->>'revision_id' = ?", r.payload, ^revision)),
        else: query

    receipt = Repo.one!(query)

    assert :ok = ProcessEvent.perform(Repo.get!(Oban.Job, receipt.job_id))

    for {role, target} <- ctx.targets, into: %{} do
      {:ok, %{deliveries: deliveries}} = RintoPMO.EventBus.lookup(receipt.id)
      %{delivery_id: key} = Enum.find(deliveries, &(&1.target_id == target))
      job = Repo.get!(Oban.Job, Repo.get!(Delivery, key).job_id)
      outcome = Deliver.perform(%{job | attempt: 1})
      first = observation(key)

      if {role, change} in [{"review", "corrected"}, {"explore", "exploration_requested"}] do
        assert outcome == {:error, :temporary}
        assert %{"status" => "accepted", "run_id" => run_id} = first
        assert :ok = Deliver.perform(%{job | attempt: 2})
        assert %{"status" => "duplicate", "run_id" => ^run_id} = observation(key)
      else
        assert outcome == :ok
      end

      {role, observation(key)}
    end
  end

  defp observation(key), do: path(key <> ".json") |> File.read!() |> Jason.decode!()
end
