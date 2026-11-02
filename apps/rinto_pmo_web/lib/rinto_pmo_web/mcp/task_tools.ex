defmodule RintoPMOWeb.MCP.TaskTools do
  @moduledoc """
  The work pool, and moving one's own work through it.

  Each tool is the CLI command of the same name, calling what
  `RintoPMOWeb.V1.TaskController` calls: the list goes through the controller's
  own filter parser (`RintoPMOWeb.V1.TaskFilter`), and every task comes back as
  `RintoPMOWeb.V1.TaskJSON` renders it. Who claims, starts, completes or
  releases is the token's actor, never an argument -- the same rule `/api/v1`
  follows.

  `task_create` and `task_update` take the fields the API's task schema
  describes instead of a JSON file: over MCP the tool's own input schema is
  that shape, so `rinto-pmo task schema` has no counterpart here.
  """

  alias RintoPMO.Tasks.Task
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Params
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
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

  @estimate %{
    "type" => ["object", "null"],
    "description" =>
      "A three-point estimate in minutes, all three or null to clear. " <>
        "Must satisfy 0 <= optimistic <= likely <= pessimistic.",
    "properties" => %{
      "optimistic" => %{"type" => "integer", "minimum" => 0},
      "likely" => %{"type" => "integer", "minimum" => 0},
      "pessimistic" => %{"type" => "integer", "minimum" => 0}
    },
    "required" => ["optimistic", "likely", "pessimistic"],
    "additionalProperties" => false
  }

  @writable_properties %{
    "title" => %{
      "type" => "string",
      "minLength" => 1,
      "maxLength" => 255,
      "description" => "One line saying what the work is"
    },
    "description" => %{
      "type" => ["string", "null"],
      "description" => "The detail, as Markdown"
    },
    "repo_id" => Schema.uuid("The single repository this task belongs to"),
    "document_id" => %{
      "type" => ["string", "null"],
      "description" => "The document this work implements"
    },
    "assignee_id" => %{
      "type" => ["string", "null"],
      "description" => "Who owns the work; `task_claim` and `task_assign` are the usual ways in"
    },
    "due_on" => %{
      "type" => ["string", "null"],
      "description" => "A deadline; it does not put the task in a week"
    },
    "planned_start_on" => %{
      "type" => ["string", "null"],
      "description" => "The earliest day this may be worked; null is the backlog"
    },
    "estimate" => @estimate,
    "difficulty" => %{
      "type" => ["integer", "null"],
      "enum" => Task.difficulties() ++ [nil],
      "description" => "A Fibonacci story point, or null to clear"
    },
    "actual_minutes" => %{
      "type" => ["integer", "null"],
      "minimum" => 0,
      "description" =>
        "How long the work actually took. Completion derives it from `started_at` when " <>
          "neither a supplied nor a stored value exists."
    }
  }

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  @doc false
  def tools do
    [
      Tool.new("task_list", &__MODULE__.task_list/2,
        title: "List tasks",
        description:
          "Lists tasks, across every project unless `project_slug` names one: capacity is " <>
            "one pool, so the unscoped list is usually the right question. " <>
            "`sort: \"plan\"` is the board's order (priority, then the day selected for, " <>
            "then age), so the first row is what the plan would reach next. " <>
            "`scheduled: false` is the backlog. `assignee_id: \"none\"` is unclaimed work; " <>
            "`mine: true` is the caller's own.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "project_slug" => %{"type" => "string", "description" => "Only this project's tasks"},
            "status" => %{"type" => "string", "enum" => Enum.sort(TaskFilter.statuses())},
            "assignee_id" => %{
              "type" => "string",
              "description" => "An actor id, or \"none\" for unclaimed tasks"
            },
            "mine" => %{
              "type" => "boolean",
              "description" => "Only the token's own tasks; not with `assignee_id`"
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
        annotations: Tool.read_only()
      ),
      Tool.new("task_show", &__MODULE__.task_show/2,
        title: "Show a task",
        description: "Every field of one task, including its plan and estimate.",
        input_schema: object(%{"task_id" => @task_id}, ["task_id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("task_stats", &__MODULE__.task_stats/2,
        title: "Show a project's task counts",
        description:
          "Counts and estimate totals for one project's board: by status, by assignee, " <>
            "overdue and unestimated.",
        input_schema:
          object(
            %{"project_slug" => %{"type" => "string", "description" => "The project's slug"}},
            ["project_slug"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("task_create", &__MODULE__.task_create/2,
        title: "Create a task",
        description:
          "Creates an open task under a leaf requirement and one of the project's " <>
            "repositories. `requirement_id` and `repo_id` are required. Priority is " <>
            "inherited from the requirement and cannot be set here.",
        input_schema:
          object(
            Map.put(@writable_properties, "project_slug", %{
              "type" => "string",
              "description" => "The project the task belongs to"
            })
            |> Map.put("requirement_id", Schema.uuid("An open leaf requirement in this project")),
            ["project_slug", "title", "requirement_id", "repo_id"]
          )
      ),
      Tool.new("task_update", &__MODULE__.task_update/2,
        title: "Update a task",
        description:
          "Changes the fields a task write may change. Absent fields are left alone and " <>
            "an explicit null clears. Status moves only through start, complete, cancel and " <>
            "reopen; `priority` and `requirement_id` are not writable.",
        input_schema: object(Map.put(@writable_properties, "task_id", @task_id), ["task_id"])
      ),
      Tool.new("task_sync", &__MODULE__.task_sync/2,
        title: "Sync an adopted task document",
        description:
          "Applies structured work read from an adopted task document. The document must " <>
            "be an unarchived, adopted `task` document with an open leaf requirement. Keys " <>
            "must stay stable across revisions. Only title, description and repo may change; " <>
            "manual edits and started work cause an atomic conflict. Omitted items and " <>
            "execution fields are preserved.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "document_id" => Schema.uuid("The task document's id"),
            "base_revision_id" => Schema.uuid("The exact revision that was read"),
            "tasks" => %{
              "type" => "array",
              "description" => "The work items in document order",
              "minItems" => 1,
              "maxItems" => 200,
              "items" => %{
                "type" => "object",
                "properties" => %{
                  "key" => %{
                    "type" => "string",
                    "pattern" => "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$",
                    "description" => "Stable identifier within this document, for example T001"
                  },
                  "title" => %{"type" => "string", "minLength" => 1, "maxLength" => 255},
                  "description" => %{"type" => ["string", "null"]},
                  "repo_id" => Schema.uuid("The repository this item's task belongs to")
                },
                "required" => ["key", "title", "repo_id"],
                "additionalProperties" => false
              }
            }
          },
          "required" => ["document_id", "base_revision_id", "tasks"],
          "additionalProperties" => false
        }
      ),
      Tool.new("task_assign", &__MODULE__.task_assign/2,
        title: "Assign a task",
        description: "Hands a task to an actor, replacing whoever held it.",
        input_schema:
          object(
            %{"task_id" => @task_id, "actor_id" => Schema.uuid("Who should own the task")},
            ["task_id", "actor_id"]
          )
      ),
      Tool.new("task_claim", &__MODULE__.task_claim/2,
        title: "Claim a task",
        description:
          "Takes an unclaimed task as the caller. Refused when somebody got there first; " <>
            "pick another task rather than retrying.",
        input_schema: object(%{"task_id" => @task_id}, ["task_id"])
      ),
      Tool.new("task_release", &__MODULE__.task_release/2,
        title: "Release a task",
        description:
          "Puts a task the caller holds back in the pool without changing its status. " <>
            "Not a cancel: the work still needs doing.",
        input_schema: object(%{"task_id" => @task_id}, ["task_id"])
      ),
      Tool.new("task_start", &__MODULE__.task_start/2,
        title: "Start a task",
        description: "Moves a task the caller holds to in progress.",
        input_schema: object(%{"task_id" => @task_id}, ["task_id"])
      ),
      Tool.new("task_complete", &__MODULE__.task_complete/2,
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
      ),
      Tool.new("task_cancel", &__MODULE__.task_cancel/2,
        title: "Cancel a task",
        description:
          "Abandons a task without deleting it, keeping what was spent on it. This is " <>
            "a decision that the work will not be done, not a pause.",
        input_schema: object(%{"task_id" => @task_id}, ["task_id"])
      ),
      Tool.new("task_reopen", &__MODULE__.task_reopen/2,
        title: "Reopen a task",
        description: "Returns a done or cancelled task to open.",
        input_schema: object(%{"task_id" => @task_id}, ["task_id"])
      ),
      Tool.new("task_delete", &__MODULE__.task_delete/2,
        title: "Delete a task",
        description:
          "Removes a task outright. Only for a row that should never have existed; use " <>
            "`task_cancel` to stop work and keep its record.",
        input_schema: object(%{"task_id" => @task_id}, ["task_id"])
      )
    ]
  end

  @doc false
  def task_list(args, ctx) do
    Reply.run(fn ->
      with {:ok, args} <- resolve_mine(args, ctx),
           {:ok, filter} <-
             args
             |> Map.delete("project_slug")
             |> Params.stringify()
             |> TaskFilter.parse() do
        tasks = list(Map.get(args, "project_slug"), filter)

        {:ok, %{tasks: Enum.map(tasks, &(&1 |> TaskJSON.data() |> Map.take(@summary_fields)))}}
      end
    end)
  end

  defp list(nil, filter), do: tasks().list_tasks(filter)

  defp list(slug, filter),
    do: tasks().list_tasks(projects().get_active_project_by_slug!(slug), filter)

  @doc false
  def task_show(%{"task_id" => id}, _ctx) do
    Reply.run(fn -> {:ok, TaskJSON.data(tasks().get_task!(id))} end)
  end

  @doc false
  def task_stats(%{"project_slug" => slug}, _ctx) do
    Reply.run(fn ->
      project = projects().get_active_project_by_slug!(slug)
      %{"data" => stats} = Reply.as_json(TaskJSON.stats(%{stats: tasks().project_stats(project)}))
      {:ok, stats}
    end)
  end

  @doc false
  def task_create(%{"project_slug" => slug} = args, _ctx) do
    Reply.run(fn ->
      project = projects().get_active_project_by_slug!(slug)

      with {:ok, task} <- tasks().create_task(project, Map.delete(args, "project_slug")) do
        {:ok, TaskJSON.data(task)}
      end
    end)
  end

  @doc false
  def task_update(%{"task_id" => id} = args, _ctx) do
    Reply.run(fn ->
      context = tasks()
      task = context.get_task!(id)

      with {:ok, task} <- context.update_task(task, Map.delete(args, "task_id")) do
        {:ok, TaskJSON.data(task)}
      end
    end)
  end

  @doc false
  def task_sync(%{"document_id" => document_id} = args, _ctx) do
    Reply.run(fn ->
      document = Utils.module(:documents).get_document!(document_id)
      attrs = Map.take(args, ["base_revision_id", "tasks"])

      with {:ok, result} <- tasks().sync_document(document, attrs) do
        %{"data" => sync} = Reply.as_json(TaskJSON.sync(%{result: result}))
        {:ok, sync}
      end
    end)
  end

  @doc false
  def task_assign(%{"task_id" => id, "actor_id" => actor_id}, _ctx) do
    Reply.run(fn ->
      context = tasks()
      task = context.get_task!(id)

      with {:ok, task} <- context.assign_task(task, actor_id) do
        {:ok, TaskJSON.data(task)}
      end
    end)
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

  @doc false
  def task_cancel(%{"task_id" => id}, ctx), do: transition(id, :cancel, %{}, ctx)

  @doc false
  def task_reopen(%{"task_id" => id}, ctx), do: transition(id, :reopen, %{}, ctx)

  @doc false
  def task_delete(%{"task_id" => id}, _ctx) do
    Reply.run(fn ->
      context = tasks()
      task = context.get_task!(id)

      with {:ok, _task} <- context.delete_task(task) do
        {:ok, "deleted task #{id}"}
      end
    end)
  end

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

  # `mine` is the CLI's spelling of "the actor this token is"; the server knows
  # that actor, so the caller does not have to look it up first.
  defp resolve_mine(%{"mine" => true, "assignee_id" => id}, _ctx) when not is_nil(id) do
    Reply.input_error("pass mine or assignee_id, not both")
  end

  defp resolve_mine(%{"mine" => true} = args, ctx) do
    {:ok, args |> Map.delete("mine") |> Map.put("assignee_id", Caller.actor(ctx).id)}
  end

  defp resolve_mine(args, _ctx), do: {:ok, Map.delete(args, "mine")}

  defp object(properties, required) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end

  defp tasks, do: Utils.module(:tasks)
  defp projects, do: Utils.module(:projects)
end
