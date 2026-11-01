defmodule RintoPMOWeb.MCP.ScheduleTools do
  @moduledoc """
  What the plan holds, what was actually worked, and how the estimates held up.

  Three reads that share a date window but not a question: `schedule` is the
  packer's forecast, `history` is what the clocks recorded, and `calibration`
  compares the two. The window parsing and its refusals are the controller's
  own (`RintoPMOWeb.V1.ScheduleParams`), so a `from` that is not a date fails
  the same way over MCP as over HTTP.
  """

  alias RintoPMO.Calendar
  alias RintoPMO.Calibration
  alias RintoPMO.Schedule
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.CalibrationJSON
  alias RintoPMOWeb.V1.ScheduleJSON
  alias RintoPMOWeb.V1.ScheduleParams

  # A year, as `ScheduleController` allows: every week past that is a
  # projection of a projection.
  @max_schedule_weeks 52

  # Two years, as `CalibrationController` allows: the window is over finished
  # work, but a chart of more than that is not read.
  @max_calibration_weeks 104

  @date %{
    "type" => "string",
    "description" => "An ISO 8601 date, for example 2026-09-07"
  }

  @project_id %{"type" => "string", "description" => "Only this project"}

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  @doc false
  def tools do
    [
      Tool.new("schedule", &__MODULE__.schedule/2,
        title: "Show the schedule",
        description:
          "What each week from `from` to `to` holds, and what did not fit. `from` defaults " <>
            "to today and `to` to `from`, so the bare call answers this week. Weeks before " <>
            "the current one are never returned: the plan is a forecast. `overflow` is work " <>
            "selected into the week that did not fit; `blocked` is work waiting on a " <>
            "prerequisite that did not fit. They are different problems. A task in no week " <>
            "at all is in the backlog, not in the plan. Not scoped to a project, because a " <>
            "week's capacity is shared across every project.",
        input_schema: Schema.object(%{"from" => @date, "to" => @date}),
        annotations: Tool.read_only()
      ),
      Tool.new("history", &__MODULE__.history/2,
        title: "Show what was worked",
        description:
          "What was actually worked between `from` and `to`, with the plan it was measured " <>
            "against. `from` defaults to the Monday of this week and `to` to today. " <>
            "`slip_weeks` is measured from the first time a task was selected into a week; " <>
            "null means it was never in the plan, which is not a slip of zero.",
        input_schema:
          Schema.object(%{"from" => @date, "to" => @date, "project_id" => @project_id}),
        annotations: Tool.read_only()
      ),
      Tool.new("calibration", &__MODULE__.calibration/2,
        title: "Show estimate calibration",
        description:
          "How estimates compared with what actually happened, by week and by story point. " <>
            "`to` defaults to today and `from` to twelve weeks before it; a window longer " <>
            "than two years, or one that ends before it starts, is refused. Expected and " <>
            "actual minutes are summed only over tasks that carry both; `comparable`, " <>
            "`unestimated` and `unmeasured` say what was included.",
        input_schema:
          Schema.object(%{"from" => @date, "to" => @date, "project_id" => @project_id}),
        annotations: Tool.read_only()
      )
    ]
  end

  @doc false
  def schedule(args, _ctx) do
    Reply.run(fn ->
      with {:ok, from} <- ScheduleParams.date(args, "from", Date.utc_today()),
           {:ok, to} <- ScheduleParams.date(args, "to", from),
           :ok <- ScheduleParams.validate_span(from, to, @max_schedule_weeks) do
        %{"data" => weeks} = Reply.as_json(ScheduleJSON.index(%{weeks: Schedule.pack(from, to)}))
        {:ok, %{weeks: weeks}}
      end
    end)
  end

  @doc false
  def history(args, _ctx) do
    Reply.run(fn ->
      with {:ok, from} <- ScheduleParams.date(args, "from", Calendar.current_week()),
           {:ok, to} <- ScheduleParams.date(args, "to", Date.utc_today()),
           {:ok, project_id} <- ScheduleParams.project(args) do
        %{"data" => records} =
          Reply.as_json(ScheduleJSON.history(%{records: Schedule.history(from, to, project_id)}))

        {:ok, %{records: records}}
      end
    end)
  end

  @doc false
  def calibration(args, _ctx) do
    Reply.run(fn ->
      with {:ok, to} <- ScheduleParams.date(args, "to", Date.utc_today()),
           {:ok, from} <- ScheduleParams.date(args, "from", Date.add(to, -7 * 12)),
           {:ok, project_id} <- ScheduleParams.project(args),
           :ok <- ScheduleParams.validate_order(from, to),
           :ok <- ScheduleParams.validate_span(from, to, @max_calibration_weeks) do
        %{"data" => data} =
          Reply.as_json(
            CalibrationJSON.index(%{
              weeks: Calibration.weeks(from, to, project_id),
              difficulty: Calibration.by_difficulty(from, to, project_id)
            })
          )

        {:ok, %{weeks: data["weeks"], difficulty: data["difficulty"]}}
      end
    end)
  end
end
