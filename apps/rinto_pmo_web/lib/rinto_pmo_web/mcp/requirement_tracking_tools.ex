defmodule RintoPMOWeb.MCP.RequirementTrackingTools do
  @moduledoc false
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Requirement}
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @statuses Requirement.status_values()

  def register(server) do
    server
    |> FastestMCP.add_middleware(&status_schema_error/2)
    |> Tool.register(tools())
  end

  # Keep input validation in the tool schema, but send the current vocabulary
  # with status errors so stale clients know which values the hard cut accepts.
  defp status_schema_error(%{method: "tools/call", target: "requirement-transition"} = op, next) do
    case next.(op) do
      {:error,
       %FastestMCP.Error{code: :invalid_params, details: %{schema: %{violations: violations}}} =
           error} ->
        if Enum.any?(violations, &match?(%{instance_path: "#/to_status", keyword: "enum"}, &1)) do
          {:ok,
           %{
             op
             | result:
                 Reply.error(:validation_error, %{
                   to_status: [Requirement.status_values_message()]
                 })
           }}
        else
          {:error, error}
        end

      response ->
        response
    end
  end

  defp status_schema_error(op, next), do: next.(op)

  def tools do
    [
      tool(
        "requirement-transition",
        "Record an explicit transition between two distinct statuses; any direction is allowed, including reopening done, failed or cancelled. " <>
          "Pass minutes only when leaving in_design or in_progress; omit it to use elapsed time. " <>
          "After a timeout, verify by the original command_id before writing again; never infer the outcome from the current status.",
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
      "minutes" =>
        Schema.integer("Minutes for the interval being closed; omit to use elapsed time",
          minimum: 0,
          maximum: Lifecycle.max_minutes()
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

  defp transition(args, ctx),
    do: with_id(args, &Lifecycle.transition(&1, Caller.actor(ctx), :mcp, Map.delete(args, "id")))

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
