defmodule RintoPMOWeb.MCP.RequirementTrackingTools do
  @moduledoc false
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Requirement, Tracking}
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @statuses Enum.map(Requirement.statuses(), &Atom.to_string/1)

  def tools do
    [
      tool(
        "requirement_tracking",
        "Current leaf estimate or descendant leaf rollup",
        &tracking/2,
        %{},
        [],
        true
      ),
      tool(
        "requirement_status_log",
        "Ordered requirement status log and effective minutes as of this read",
        &status_log/2,
        %{},
        [],
        true
      ),
      tool(
        "requirement_estimate_history",
        "Immutable forecasts, comparable actuals and error metrics",
        &history/2,
        %{},
        [],
        true
      ),
      tool(
        "requirement_estimate_request_show",
        "Read a request and its frozen estimator input",
        &get_request/2,
        request_id(),
        ["request_id"],
        true
      ),
      tool(
        "requirement_transition",
        "Record an explicit state transition; use whole-item Multica review evidence for a leaf entering waiting_acceptance from executing.",
        &transition/2,
        transition_properties(),
        ~w(command_id expected_sequence to_status)
      ),
      tool(
        "requirement_estimate_request",
        "Create a human-requested leaf estimate (initial or explicit reestimate); this does not invoke AI automatically.",
        &request/2,
        request_properties(),
        ~w(request_id kind expected_sequence expected_scope_revision)
      ),
      tool(
        "requirement_estimate_retry",
        "Retry a failed request as a human, reusing its frozen input and cutoff.",
        &retry/2,
        Map.put(request_id(), "expected_attempt", positive("Current failed attempt")),
        ~w(request_id expected_attempt)
      ),
      tool(
        "requirement_estimate_resolve",
        "An authorized Multica estimator records a result or visible failure for the specified attempt.",
        &resolve/2,
        resolution_properties(),
        ~w(request_id attempt state)
      )
    ]
  end

  defp tool(name, description, handler, props, required, read_only? \\ false) do
    Tool.new(name, handler,
      title: description,
      description: description,
      input_schema:
        Schema.object(Map.put(props, "id", Schema.uuid("Requirement ID")), ["id" | required]),
      annotations: if(read_only?, do: Tool.read_only(), else: %{idempotentHint: true})
    )
  end

  defp transition_properties do
    %{
      "command_id" => Schema.uuid("Reuse this command UUID on retry"),
      "expected_sequence" => positive("Sequence observed before this command"),
      "to_status" => Schema.enum("Next requirement status", @statuses),
      "review_evidence" =>
        Schema.object(
          %{
            "issue_id" => Schema.uuid("Main Multica issue for this requirement"),
            "evidence" =>
              Schema.string(
                "Whole-item review pass, acceptance criteria, testable version and verification results"
              )
          },
          ~w(issue_id evidence)
        )
    }
  end

  defp request_properties do
    Map.merge(request_id(), %{
      "kind" => Schema.enum("Kind of estimate", ~w(initial reestimate)),
      "expected_sequence" => positive("Observed status sequence"),
      "expected_scope_revision" => positive("Observed requirement scope revision")
    })
  end

  defp resolution_properties do
    Map.merge(request_id(), %{
      "attempt" => positive("Attempt whose frozen input was estimated"),
      "state" => Schema.enum("Success or visible failure", ~w(succeeded failed)),
      "reason" => Schema.string("Failure reason when state is failed"),
      "result" =>
        Schema.object(
          %{
            "estimated_minutes" => Schema.integer("Effective minutes remaining", minimum: 0),
            "difficulty" => Schema.string("Difficulty judgment from the available evidence"),
            "rationale" => Schema.string("Reasons tied to this requirement's frozen scope"),
            "uncertainty" => Schema.string("Unknowns and implications"),
            "skill_version" => Schema.string("Version of the estimator/correction skill used"),
            "reference_snapshot_ids" =>
              Schema.array(
                "Comparable references, empty for cold start",
                Schema.uuid("Snapshot UUID")
              )
          },
          ~w(estimated_minutes difficulty rationale uncertainty skill_version reference_snapshot_ids)
        )
    })
  end

  defp request_id,
    do: %{
      "request_id" => Schema.uuid("Estimate request UUID (also the snapshot ID after success)")
    }

  defp positive(description), do: Schema.integer(description, minimum: 1)

  defp tracking(args, _ctx), do: with_id(args, &Tracking.summary/1)
  defp status_log(args, _ctx), do: with_id(args, &Tracking.status_log/1)
  defp history(args, _ctx), do: with_id(args, &Tracking.history/1)
  defp get_request(args, _ctx), do: with_request(args, &Estimates.get/2)

  defp transition(args, ctx),
    do: with_id(args, &Lifecycle.transition(&1, Caller.actor(ctx), :mcp, args))

  defp request(args, ctx), do: with_id(args, &Estimates.request(&1, Caller.actor(ctx), args))
  defp retry(args, ctx), do: with_request(args, &Estimates.retry(&1, &2, Caller.actor(ctx), args))

  defp resolve(args, ctx),
    do: with_request(args, &Estimates.resolve(&1, &2, Caller.actor(ctx), args))

  defp with_id(%{"id" => value}, fun), do: Reply.run(fn -> apply_id(value, fun) end)

  defp with_request(%{"id" => id, "request_id" => request_id}, fun) do
    with_id(%{"id" => id}, fn id -> apply_id(request_id, &fun.(id, &1)) end)
  end

  defp apply_id(value, fun) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> fun.(id)
      :error -> {:error, :bad_request}
    end
  end
end
