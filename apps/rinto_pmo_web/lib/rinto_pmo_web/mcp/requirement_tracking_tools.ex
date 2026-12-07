defmodule RintoPMOWeb.MCP.RequirementTrackingTools do
  @moduledoc false
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Requirement, Tracking}
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @statuses Enum.map(Requirement.statuses(), &Atom.to_string/1)

  def tools do
    [
      tool(
        "requirement_tracking",
        "Read whole-duration timing. Parent estimates and missing counts include open and completed unarchived descendant leaves once. Cancelled leaves retain legacy treatment (actual only) pending a paired comparison policy.",
        &tracking/2,
        %{},
        [],
        Tool.read_only()
      ),
      tool(
        "requirement_status_log",
        "Ordered requirement status log and effective minutes as of this read",
        &status_log/2,
        %{},
        [],
        Tool.read_only()
      ),
      tool(
        "requirement-transition",
        "Record an explicit state transition; use whole-item Multica review evidence for a leaf entering waiting_acceptance from executing.",
        &transition/2,
        transition_properties(),
        ~w(command_id expected_sequence to_status),
        %{idempotentHint: true}
      ),
      tool(
        "requirement-set_estimate",
        "Replace a leaf's whole-duration estimate and independent difficulty and complexity. Include all analysis, implementation and acceptance, even work already done; exclude waiting. Last successful write wins; it does not change updated_at.",
        &replace_estimate/2,
        estimate_properties(),
        ~w(optimistic likely pessimistic difficulty complexity),
        %{idempotentHint: false}
      )
    ]
  end

  defp tool(name, description, handler, props, required, annotations) do
    Tool.new(name, handler,
      title: description,
      description: description,
      input_schema:
        Schema.object(Map.put(props, "id", Schema.uuid("Requirement ID")), ["id" | required]),
      annotations: annotations
    )
  end

  defp transition_properties do
    %{
      "command_id" => Schema.uuid("Reuse this command UUID on retry"),
      "expected_sequence" => Schema.integer("Sequence observed before this command", minimum: 1),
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

  defp estimate_properties do
    %{
      "optimistic" =>
        minutes(
          "Optimistic total effective minutes from start to delivery, including work already done"
        ),
      "likely" =>
        minutes("Most likely total effective minutes from start to delivery, at least optimistic"),
      "pessimistic" =>
        minutes("Pessimistic total effective minutes from start to delivery, at least likely"),
      "difficulty" => %{"type" => "integer", "enum" => Estimates.difficulties()},
      "complexity" =>
        Schema.integer("How strongly the leaf's constraints interact", minimum: 1, maximum: 5)
    }
  end

  defp minutes(description),
    do: Schema.integer(description, minimum: 0, maximum: Estimates.max_minutes())

  defp tracking(args, _ctx), do: with_id(args, &Tracking.summary/1)
  defp status_log(args, _ctx), do: with_id(args, &Tracking.status_log/1)

  defp transition(args, ctx),
    do: with_id(args, &Lifecycle.transition(&1, Caller.actor(ctx), :mcp, args))

  defp replace_estimate(args, _ctx),
    do: with_id(args, &Estimates.replace(&1, Map.delete(args, "id")))

  defp with_id(%{"id" => value}, fun) do
    Reply.run(fn ->
      case Ecto.UUID.cast(value) do
        {:ok, id} -> fun.(id)
        :error -> {:error, :bad_request}
      end
    end)
  end
end
