defmodule RintoPMOWeb.V1.TaskFilter do
  @moduledoc """
  Reads a task list's filters out of request parameters.

  Shared by `RintoPMOWeb.V1.TaskController` and the MCP task tools, so both
  answer the same question about the same parameters with the same refusals.
  The parameters are strings because that is what a query string carries; the
  MCP side converts its typed arguments to this shape rather than keeping a
  second parser that could drift from this one.
  """

  alias RintoPMO.Tasks.Task

  @statuses Map.new(Task.statuses(), &{Atom.to_string(&1), &1})
  @priorities Task.priorities()

  # `plan` is the board's own order -- priority, then the day the task was
  # selected for, then age. Named for what it answers ("what would the plan do
  # next") rather than for the columns it sorts on, which are three and would
  # make a parameter nobody could remember.
  @sorts %{"oldest" => :oldest, "plan" => :plan}

  @doc "The status names a filter accepts."
  @spec statuses() :: [String.t()]
  def statuses, do: Map.keys(@statuses)

  @doc "The sort names a filter accepts."
  @spec sorts() :: [String.t()]
  def sorts, do: Map.keys(@sorts)

  @spec parse(map()) :: {:ok, map()} | {:error, :bad_request, map()}
  def parse(params) do
    with :ok <- reject_wbs_filters(params),
         {:ok, filter} <- enum_filter(params, %{}, "status", :status, @statuses),
         {:ok, filter} <- assignee_filter(params, filter),
         {:ok, filter} <- document_filter(params, filter),
         {:ok, filter} <- repo_filter(params, filter),
         {:ok, filter} <- boolean_filter(params, filter, "live", :live),
         {:ok, filter} <- boolean_filter(params, filter, "overdue", :overdue),
         {:ok, filter} <- priority_filter(params, filter),
         {:ok, filter} <- boolean_filter(params, filter, "scheduled", :scheduled) do
      enum_filter(params, filter, "sort", :sort, @sorts)
    end
  end

  @doc """
  Puts `value` into `filter` under `key` when it is a UUID, or refuses naming
  `parameter`.
  """
  @spec uuid_filter(String.t(), map(), atom(), String.t()) ::
          {:ok, map()} | {:error, :bad_request, map()}
  def uuid_filter(value, filter, key, parameter) do
    case UUIDv7.cast(value) do
      {:ok, id} -> {:ok, Map.put(filter, key, id)}
      :error -> {:error, :bad_request, %{parameter => ["is invalid"]}}
    end
  end

  defp repo_filter(params, filter) do
    case Map.get(params, "repo_id") do
      nil -> {:ok, filter}
      value -> uuid_filter(value, filter, :repo_id, "repo_id")
    end
  end

  defp reject_wbs_filters(params) do
    case Enum.find(["kind", "parent_id"], &Map.has_key?(params, &1)) do
      nil -> :ok
      field -> {:error, :bad_request, %{field => ["is no longer supported"]}}
    end
  end

  # `scheduled=false` is the backlog, and it is a filter rather than a status
  # for the reason there is no `:backlog` status: which slot of the plan a task
  # sits in is a many-valued question, and the column that answers it is
  # `planned_start_on`.
  defp priority_filter(params, filter) do
    case Map.get(params, "priority") do
      nil ->
        {:ok, filter}

      value ->
        case Integer.parse(value) do
          {priority, ""} when priority in @priorities ->
            {:ok, Map.put(filter, :priority, priority)}

          _invalid ->
            {:error, :bad_request, %{"priority" => ["is invalid"]}}
        end
    end
  end

  defp enum_filter(params, filter, parameter, key, allowed) do
    case Map.get(params, parameter) do
      nil ->
        {:ok, filter}

      value ->
        case Map.fetch(allowed, value) do
          {:ok, parsed} -> {:ok, Map.put(filter, key, parsed)}
          :error -> {:error, :bad_request, %{parameter => ["is invalid"]}}
        end
    end
  end

  # `none` selects unassigned tasks; an absent parameter leaves ownership unfiltered.
  defp assignee_filter(params, filter) do
    case Map.get(params, "assignee_id") do
      nil -> {:ok, filter}
      "none" -> {:ok, Map.put(filter, :assignee_id, nil)}
      value -> uuid_filter(value, filter, :assignee_id, "assignee_id")
    end
  end

  defp document_filter(params, filter) do
    case Map.get(params, "document_id") do
      nil -> {:ok, filter}
      value -> uuid_filter(value, filter, :document_id, "document_id")
    end
  end

  defp boolean_filter(params, filter, parameter, key) do
    case Map.get(params, parameter) do
      nil -> {:ok, filter}
      "true" -> {:ok, Map.put(filter, key, true)}
      "false" -> {:ok, Map.put(filter, key, false)}
      _invalid -> {:error, :bad_request, %{parameter => ["is invalid"]}}
    end
  end
end
