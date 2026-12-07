defmodule RintoPMO.Requirements.Scheduling do
  @moduledoc "Stores a single start-date intent per leaf; allocations are derived from the current plan."
  import Ecto.Query

  alias RintoPMO.Calendar
  alias RintoPMO.Projects.Project
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Lifecycle, Requirement, Tree}
  alias RintoPMO.Requirements.Scheduling.Plan

  @type intent :: %{requirement_id: Ecto.UUID.t(), planned_start_on: Date.t()}
  @type request_result :: %{
          requirement_id: Ecto.UUID.t(),
          planned_start_on: Date.t(),
          added: [intent()],
          skipped: [%{requirement_id: Ecto.UUID.t(), reason: :already_scheduled | :unestimated}],
          added_count: non_neg_integer(),
          skipped_count: non_neg_integer()
        }
  @type error :: {:error, :not_found} | {:error, :bad_request, map()}

  @doc "Adds only new, estimated open leaves in the selected subtree."
  @spec request(Ecto.UUID.t(), map()) :: {:ok, request_result()} | error()
  def request(id, attrs), do: request(id, attrs, :subtree)

  @doc "Leaf-only variant that checks eligibility under the same lock as insertion."
  @spec request_leaf(Ecto.UUID.t(), map()) :: {:ok, request_result()} | error()
  def request_leaf(id, attrs), do: request(id, attrs, :leaf)

  defp request(id, attrs, scope) do
    with {:ok, day} <- cast_day(attrs, :optional) do
      with_tree(id, &add_to_tree(&1, &2, day, scope))
    end
  end

  defp add_to_tree(id, tree, day, scope) do
    with :ok <- validate_scope(scope, tree, id) do
      {:ok, add(id, day, Tree.open_structural_leaves(tree, [id]))}
    end
  end

  @doc "Explicitly changes the start date of an already planned, open leaf."
  @spec reschedule(Ecto.UUID.t(), map()) :: {:ok, intent()} | error()
  def reschedule(id, attrs) do
    with {:ok, day} <- cast_day(attrs, :required) do
      with_tree(id, &move(&1, &2, day))
    end
  end

  defp move(id, tree, day) do
    with :ok <- validate_scope(:leaf, tree, id),
         :ok <- require_intent_and_estimate(tree, id) do
      save([id], day)
      {:ok, intent(id, day)}
    end
  end

  @doc "Clears only the start-date intent. Removing a backlogged leaf is a no-op."
  @spec remove(Ecto.UUID.t()) :: {:ok, :removed} | error()
  def remove(id) do
    with_tree(id, fn id, tree ->
      with :ok <- validate_scope(:leaf, tree, id) do
        save([id], nil)
        {:ok, :removed}
      end
    end)
  end

  @doc "Reads global capacity and per-leaf allocations for the inclusive date window."
  @spec plan(Date.t(), Date.t()) :: [Plan.day()]
  def plan(%Date{} = from, %Date{} = to), do: Plan.build(from, to)

  @doc "Groups the shared plan's in-window allocations by leaf, for lists before pagination."
  @spec by_requirement(Date.t(), Date.t()) :: %{Ecto.UUID.t() => [Plan.allocation()]}
  def by_requirement(from, to) do
    from
    |> plan(to)
    |> Enum.flat_map(& &1.allocations)
    |> Enum.group_by(& &1.requirement_id)
  end

  defp with_tree(value, command) do
    with {:ok, id} <- cast_id(value) do
      Repo.transact(fn -> locked_command(id, command) end)
      |> unwrap_error()
    end
  end

  defp unwrap_error({:error, {:bad_request, details}}), do: {:error, :bad_request, details}
  defp unwrap_error(result), do: result

  defp locked_command(id, command) do
    case Repo.get(Requirement, id) do
      nil ->
        {:error, :not_found}

      requirement ->
        # The same project lock serializes hierarchy changes, lifecycle writes
        # and estimates, as well as competing single-leaf and subtree drags.
        project = Lifecycle.lock_project(requirement.project_id)
        tree = Tree.load([project.id])

        if open_hierarchy?(project, tree, id) do
          command.(id, tree)
        else
          invalid(:id, "must belong to an open hierarchy in an active project")
        end
    end
  end

  defp open_hierarchy?(%Project{status: :active}, tree, id),
    do: Enum.all?(Tree.ancestry(tree, id), &Tree.open?/1)

  defp open_hierarchy?(_project, _tree, _id), do: false

  defp validate_scope(:subtree, _tree, _id), do: :ok

  defp validate_scope(:leaf, tree, id) do
    if Enum.any?(tree, &(&1.parent_id == id)),
      do: invalid(:id, "must be a leaf requirement"),
      else: :ok
  end

  defp require_intent_and_estimate(tree, id) do
    case Enum.find(tree, &(&1.id == id)) do
      %Requirement{planned_start_on: nil} -> invalid(:id, "must already be scheduled")
      %Requirement{estimate_optimistic: nil} -> invalid(:id, "estimate the requirement first")
      %Requirement{} -> :ok
    end
  end

  defp add(id, day, leaves) do
    {added, skipped} = Enum.split_with(leaves, &(skip_reason(&1) == nil))
    ids = Enum.map(added, & &1.id)
    save(ids, day)

    %{
      requirement_id: id,
      planned_start_on: day,
      added: Enum.map(ids, &intent(&1, day)),
      skipped: Enum.map(skipped, &%{requirement_id: &1.id, reason: skip_reason(&1)}),
      added_count: length(ids),
      skipped_count: length(skipped)
    }
  end

  defp skip_reason(%Requirement{planned_start_on: %Date{}}), do: :already_scheduled
  defp skip_reason(%Requirement{estimate_optimistic: nil}), do: :unestimated
  defp skip_reason(%Requirement{}), do: nil

  defp intent(id, day), do: %{requirement_id: id, planned_start_on: day}

  defp save([], _day), do: :ok

  defp save(ids, day) do
    Repo.update_all(from(r in Requirement, where: r.id in ^ids), set: [planned_start_on: day])
    :ok
  end

  defp cast_id(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> invalid_id()
    end
  end

  defp cast_id(_value), do: invalid_id()
  defp invalid_id, do: {:error, :bad_request, %{id: ["must be a requirement UUID"]}}

  defp cast_day(attrs, :optional) when attrs == %{} do
    {:ok, next_work_date(Date.utc_today())}
  end

  defp cast_day(%{"planned_start_on" => value} = attrs, _mode)
       when map_size(attrs) == 1 and is_binary(value) and byte_size(value) == 10 do
    case Date.from_iso8601(value) do
      {:ok, %Date{year: year} = day} when year > 0 -> {:ok, day}
      _ -> invalid_day()
    end
  end

  defp cast_day(_attrs, _mode), do: invalid_day()

  defp invalid_day,
    do: {:error, :bad_request, %{planned_start_on: ["supply only an ISO 8601 date"]}}

  defp invalid(field, message), do: {:error, {:bad_request, %{field => [message]}}}

  defp next_work_date(from) do
    last = Date.add(from, 27)
    calendar = Calendar.load(from, last)

    Enum.find(Date.range(from, last), &(Calendar.capacity_on(calendar, &1) > 0)) ||
      next_work_date(Date.add(last, 1))
  end
end
