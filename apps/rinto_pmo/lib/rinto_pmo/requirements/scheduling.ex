defmodule RintoPMO.Requirements.Scheduling do
  @moduledoc "Reserves stable daily capacity for each leaf and keeps its earliest requested date."

  alias RintoPMO.Calendar
  alias RintoPMO.Projects.Project
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Requirement, Tree}
  alias RintoPMO.Requirements.Scheduling.{Placement, Plan, Reservations}

  @type intent :: %{requirement_id: Ecto.UUID.t(), planned_start_on: Date.t()}
  @type request_result :: %{
          requirement_id: Ecto.UUID.t(),
          planned_start_on: Date.t(),
          added: [intent()],
          skipped: [
            %{
              requirement_id: Ecto.UUID.t(),
              reason: :already_scheduled | :unestimated | :no_capacity
            }
          ],
          added_count: non_neg_integer(),
          skipped_count: non_neg_integer()
        }
  @type error :: {:error, :not_found | :schedule_no_capacity} | {:error, :bad_request, map()}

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
         {:ok, estimate} <- require_intent_and_estimate(tree, id),
         :ok <- place(id, day, estimate.expected) do
      {:ok, intent(id, day)}
    end
  end

  defp place(id, day, minutes) do
    Reservations.lock()

    case Placement.find(Reservations.availability(day, id), minutes) do
      {:ok, slots} -> Reservations.replace(id, day, slots)
      :no_capacity -> {:error, :schedule_no_capacity}
    end
  end

  @doc "Clears only the start-date intent. Removing a backlogged leaf is a no-op."
  @spec remove(Ecto.UUID.t()) :: {:ok, :removed} | error()
  def remove(id) do
    with_tree(id, fn id, tree ->
      with :ok <- validate_scope(:leaf, tree, id) do
        Reservations.clear([id])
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
    |> Reservations.list(to)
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
      %Requirement{} = leaf -> {:ok, Estimates.current(leaf)}
    end
  end

  defp add(id, day, leaves) do
    Reservations.lock()
    available = Reservations.availability(day)

    {added, skipped, _available} =
      Enum.reduce(leaves, {[], [], available}, &try_add(&1, day, &2))

    %{
      requirement_id: id,
      planned_start_on: day,
      added: Enum.reverse(added),
      skipped: Enum.reverse(skipped),
      added_count: length(added),
      skipped_count: length(skipped)
    }
  end

  defp try_add(leaf, day, {added, skipped, available}) do
    case placement(leaf, available) do
      {:ok, slots} ->
        Reservations.replace(leaf.id, day, slots)
        {[intent(leaf.id, day) | added], skipped, Placement.reserve(available, slots)}

      {:skip, reason} ->
        {added, [%{requirement_id: leaf.id, reason: reason} | skipped], available}
    end
  end

  defp placement(leaf, available) do
    case skip_reason(leaf) do
      nil ->
        case Placement.find(available, Estimates.current(leaf).expected) do
          :no_capacity -> {:skip, :no_capacity}
          choice -> choice
        end

      reason ->
        {:skip, reason}
    end
  end

  defp skip_reason(%Requirement{planned_start_on: %Date{}}), do: :already_scheduled
  defp skip_reason(%Requirement{estimate_optimistic: nil}), do: :unestimated
  defp skip_reason(%Requirement{}), do: nil

  defp intent(id, day), do: %{requirement_id: id, planned_start_on: day}

  defp cast_id(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> invalid_id()
    end
  end

  defp cast_id(_value), do: invalid_id()
  defp invalid_id, do: {:error, :bad_request, %{id: ["must be a requirement UUID"]}}

  defp cast_day(attrs, :optional) when attrs == %{} do
    {:ok, Calendar.planning_today()}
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
end
