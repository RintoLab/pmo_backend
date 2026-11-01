defmodule RintoPMOWeb.MCP.TaskTools do
  @moduledoc """
  Reading the pool and moving one's own work through it.

  Each tool is the CLI command of the same name, calling what
  `RintoPMOWeb.V1.TaskController` calls: the list goes through the controller's
  own filter parser (`RintoPMOWeb.V1.TaskFilter`), and every task comes back as
  `RintoPMOWeb.V1.TaskJSON` renders it. Who claims, starts or releases is the
  token's actor, never an argument -- the same rule `/api/v1` follows.
  """

  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.V1.TaskFilter
  alias RintoPMOWeb.V1.TaskJSON

  @task_id %{"type" => "string", "description" => "The task's id"}

  # What a row of the list says. The CLI prints id, status, assignee and title;
  # the plan's own columns are here too because `sort: "plan"` sends an agent to
  # the first row, and it should be able to see why that row is first.
  @summary_fields [
    :id,
    :title,
    :status,
    :assignee_id,
    :priority,
    :planned_start_on,
    :requirement_id,
    :repo_id
  ]

  @doc false
  def register(server) do
    server
    |> FastestMCP.add_tool("task_list", &__MODULE__.task_list/2,
      title: "List tasks",
      description:
        "Lists tasks, across every project unless `project_slug` names one: capacity is " <>
          "one pool, so the unscoped list is usually the right question. " <>
          "`sort: \"plan\"` is the board's order (priority, then the day selected for, " <>
          "then age), so the first row is what the plan would reach next. " <>
          "`scheduled: false` is the backlog. `assignee_id: \"none\"` is unclaimed work.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "project_slug" => %{"type" => "string", "description" => "Only this project's tasks"},
          "status" => %{"type" => "string", "enum" => Enum.sort(TaskFilter.statuses())},
          "assignee_id" => %{
            "type" => "string",
            "description" => "An actor id, or \"none\" for unclaimed tasks"
          },
          "repo_id" => %{"type" => "string"},
          "document_id" => %{"type" => "string"},
          "live" => %{
            "type" => "boolean",
            "description" => "Only tasks still open or in progress"
          },
          "overdue" => %{"type" => "boolean"},
          "scheduled" => %{"type" => "boolean", "description" => "false is the backlog"},
          "priority" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
          "sort" => %{"type" => "string", "enum" => Enum.sort(TaskFilter.sorts())}
        },
        "additionalProperties" => false
      },
      annotations: %{readOnlyHint: true, idempotentHint: true}
    )
    |> FastestMCP.add_tool("task_show", &__MODULE__.task_show/2,
      title: "Show a task",
      description: "Every field of one task, including its plan and estimate.",
      input_schema: object(%{"task_id" => @task_id}, ["task_id"]),
      annotations: %{readOnlyHint: true, idempotentHint: true}
    )
    |> FastestMCP.add_tool("task_claim", &__MODULE__.task_claim/2,
      title: "Claim a task",
      description:
        "Takes an unclaimed task as the caller. Refused when somebody got there first; " <>
          "pick another task rather than retrying.",
      input_schema: object(%{"task_id" => @task_id}, ["task_id"])
    )
    |> FastestMCP.add_tool("task_start", &__MODULE__.task_start/2,
      title: "Start a task",
      description: "Moves a task the caller holds to in progress.",
      input_schema: object(%{"task_id" => @task_id}, ["task_id"])
    )
    |> FastestMCP.add_tool("task_complete", &__MODULE__.task_complete/2,
      title: "Complete a task",
      description:
        "Marks a task the caller holds as done. Without `actual_minutes` the duration is " <>
          "derived from when it was started; pass it when you know a more accurate value.",
      input_schema:
        object(
          %{
            "task_id" => @task_id,
            "actual_minutes" => %{"type" => "integer", "minimum" => 0}
          },
          ["task_id"]
        )
    )
    |> FastestMCP.add_tool("task_release", &__MODULE__.task_release/2,
      title: "Release a task",
      description:
        "Puts a task the caller holds back in the pool without changing its status. " <>
          "Not a cancel: the work still needs doing.",
      input_schema: object(%{"task_id" => @task_id}, ["task_id"])
    )
  end

  @doc false
  def task_list(args, _ctx) do
    Reply.run(fn ->
      with {:ok, filter} <-
             args |> Map.delete("project_slug") |> as_params() |> TaskFilter.parse() do
        tasks = list(Map.get(args, "project_slug"), filter)

        {:ok, %{tasks: Enum.map(tasks, &(&1 |> TaskJSON.data() |> Map.take(@summary_fields)))}}
      end
    end)
  end

  defp list(nil, filter), do: tasks().list_tasks(filter)

  defp list(slug, filter),
    do: tasks().list_tasks(Utils.module(:projects).get_active_project_by_slug!(slug), filter)

  @doc false
  def task_show(%{"task_id" => id}, _ctx) do
    Reply.run(fn -> {:ok, TaskJSON.data(tasks().get_task!(id))} end)
  end

  @doc false
  def task_claim(%{"task_id" => id}, ctx) do
    Reply.run(fn ->
      context = tasks()

      with {:ok, task} <- context.claim_task(context.get_task!(id), Caller.actor(ctx).id) do
        {:ok, TaskJSON.data(task)}
      end
    end)
  end

  @doc false
  def task_release(%{"task_id" => id}, ctx) do
    Reply.run(fn ->
      context = tasks()

      with {:ok, task} <- context.release_task(context.get_task!(id), Caller.actor(ctx).id) do
        {:ok, TaskJSON.data(task)}
      end
    end)
  end

  @doc false
  def task_start(%{"task_id" => id}, ctx), do: transition(id, :start, %{}, ctx)

  @doc false
  def task_complete(%{"task_id" => id} = args, ctx),
    do: transition(id, :complete, Map.take(args, ["actual_minutes"]), ctx)

  # The context decides which events refuse a caller who is not holding the
  # task, as it does for the controller.
  defp transition(id, event, attrs, ctx) do
    Reply.run(fn ->
      context = tasks()
      task = context.get_task!(id)

      with {:ok, task} <- context.transition_task(task, event, Caller.actor(ctx).id, attrs) do
        {:ok, TaskJSON.data(task)}
      end
    end)
  end

  # Typed arguments back to the strings a query string carries, so the one
  # parser behind `GET /tasks` reads them.
  defp as_params(args), do: Map.new(args, fn {key, value} -> {key, to_string(value)} end)

  defp object(properties, required) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end

  defp tasks, do: Utils.module(:tasks)
end
