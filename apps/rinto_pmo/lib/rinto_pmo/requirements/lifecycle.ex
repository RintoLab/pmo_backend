defmodule RintoPMO.Requirements.Lifecycle do
  @moduledoc "Explicit, idempotent requirement state commands and their transactional log."
  import Ecto.Query

  alias RintoPMO.Actors.Actor
  alias RintoPMO.EventBus
  alias RintoPMO.Projects.Project
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Requirement, StatusEntry, Tree}

  @open Requirement.open_statuses()
  @path @open ++ [:completed]
  @type channel :: :rest | :mcp
  @type outcome :: {:ok, map()} | {:error, atom() | Ecto.Changeset.t()}

  @spec transition(Ecto.UUID.t(), Actor.t(), channel(), map()) :: outcome()
  def transition(id, %Actor{} = actor, channel, attrs) do
    with {:ok, command} <- parse(attrs) do
      Repo.transact(fn ->
        lock_project_for(id)
        current = Repo.get!(Requirement, id)
        apply_command(current, actor, channel, command)
      end)
    end
  end

  # Holding the project row serializes tree/status/scope writes, including a
  # parent completion racing a descendant reopen, without locking every node.
  @doc false
  def lock_project(project_id) do
    Repo.one!(from p in Project, where: p.id == ^project_id, lock: "FOR UPDATE")
  end

  @doc false
  def lock_project_for(id) do
    requirement = Repo.get!(Requirement, id)
    lock_project(requirement.project_id)
  end

  @doc false
  def record_creation(requirement, actor_id, channel) do
    Repo.insert(%StatusEntry{
      requirement_id: requirement.id,
      actor_id: actor_id,
      sequence: 1,
      to_status: :waiting_analysis,
      occurred_at: requirement.inserted_at,
      leaf_at_transition: true,
      source: to_string(channel)
    })
  end

  def entries(id) do
    Repo.all(from e in StatusEntry, where: e.requirement_id == ^id, order_by: e.sequence)
  end

  def cutoff(entries) do
    now = DateTime.utc_now()

    case List.last(entries) do
      %{occurred_at: last} -> if(DateTime.before?(now, last), do: last, else: now)
      nil -> now
    end
  end

  defp parse(
         %{"command_id" => command_id, "expected_sequence" => expected, "to_status" => status} =
           attrs
       )
       when is_integer(expected) and expected > 0 do
    with {:ok, command_id} <- Ecto.UUID.cast(command_id),
         {:ok, next} <- Ecto.Enum.cast_value(Requirement, :status, status),
         {:ok, review} <- review_evidence(attrs["review_evidence"]) do
      {:ok, %{id: command_id, expected: expected, next: next, review: review}}
    else
      _ -> {:error, :validation_error}
    end
  end

  defp parse(_), do: {:error, :validation_error}

  defp review_evidence(nil), do: {:ok, nil}

  defp review_evidence(%{"issue_id" => id, "evidence" => evidence})
       when is_binary(evidence) and byte_size(evidence) in 1..16_384 do
    with {:ok, id} <- Ecto.UUID.cast(id),
         true <- String.trim(evidence) != "" and not String.contains?(evidence, <<0>>) do
      {:ok, %{"issue_id" => id, "evidence" => evidence}}
    end
  end

  defp review_evidence(_), do: :error

  defp apply_command(current, actor, channel, command) do
    case Repo.get_by(StatusEntry, requirement_id: current.id, command_id: command.id) do
      nil -> new_command(current, actor, channel, command)
      entry -> replay(entry, actor, command)
    end
  end

  defp replay(entry, actor, command) do
    if entry.sequence == command.expected + 1 and entry.actor_id == actor.id and
         entry.to_status == command.next and entry.review_evidence == command.review do
      {:ok, StatusEntry.view(entry)}
    else
      {:error, :request_id_conflict}
    end
  end

  defp new_command(current, actor, channel, command) do
    leaf? = Tree.leaf?(current.id)

    with :ok <- writable(current),
         :ok <- expected_sequence(current, command),
         :ok <- validate_edge(current, actor, command, leaf?) do
      append(current, actor, channel, command, leaf?)
    end
  end

  def writable(%Requirement{archived_at: nil, project_id: project_id}) do
    case Repo.get!(Project, project_id) do
      %Project{status: :active} -> :ok
      _ -> {:error, :requirement_read_only}
    end
  end

  def writable(%Requirement{}), do: {:error, :requirement_read_only}

  defp expected_sequence(%{status_sequence: n}, %{expected: n}), do: :ok
  defp expected_sequence(_, _), do: {:error, :requirement_version_conflict}

  defp validate_edge(current, actor, %{next: next, review: review}, leaf?) do
    with :ok <- validate_phase(current.status, next, actor, leaf?, review) do
      validate_tree_edge(current, next, leaf?)
    end
  end

  defp validate_phase(from, next, actor, leaf?, review) do
    review_required? = leaf? and from == :executing and next == :waiting_acceptance

    cond do
      not allowed?(from, next) -> {:error, :invalid_requirement_transition}
      next == :completed and actor.source != :human -> {:error, :requirement_actor_forbidden}
      review_required? != is_map(review) -> {:error, :requirement_review_evidence}
      true -> :ok
    end
  end

  defp validate_tree_edge(current, :completed, false) do
    if open_descendant?(current), do: {:error, :requirement_open_descendants}, else: :ok
  end

  defp validate_tree_edge(%{status: :completed} = current, next, _) when next in @open do
    if open_ancestors?(current), do: :ok, else: {:error, :invalid_requirement_transition}
  end

  defp validate_tree_edge(_, _, _), do: :ok

  defp allowed?(from, :cancelled), do: from in @open
  defp allowed?(:completed, next), do: next in [:waiting_execution, :executing]

  defp allowed?(from, next) when from in @open and next in @path do
    i = Enum.find_index(@path, &(&1 == from))
    j = Enum.find_index(@path, &(&1 == next))
    j < i or j == i + 1
  end

  defp allowed?(_, _), do: false

  defp open_descendant?(current) do
    [current.project_id]
    |> Tree.load()
    |> Tree.active_descendants(current.id)
    |> Enum.any?(&Tree.open?/1)
  end

  defp open_ancestors?(current) do
    [current.project_id]
    |> Tree.load()
    |> Tree.ancestry(current.id)
    |> Enum.reject(&(&1.id == current.id))
    |> Enum.all?(&Tree.open?/1)
  end

  defp append(current, actor, channel, command, leaf?) do
    previous =
      Repo.get_by!(StatusEntry, requirement_id: current.id, sequence: current.status_sequence)

    entry =
      Repo.insert!(%StatusEntry{
        requirement_id: current.id,
        actor_id: actor.id,
        sequence: current.status_sequence + 1,
        from_status: current.status,
        to_status: command.next,
        occurred_at: cutoff([previous]),
        source: if(command.review, do: "multica_review_pass", else: to_string(channel)),
        command_id: command.id,
        review_evidence: command.review,
        leaf_at_transition: leaf?
      })

    with {:ok, _} <-
           current
           |> Ecto.Changeset.change(status: command.next, status_sequence: entry.sequence)
           |> Repo.update(),
         :ok <- clear_closed_schedule(current, command.next),
         :ok <- EventBus.record_requirement_status(entry.id, payload(current, entry)) do
      {:ok, StatusEntry.view(entry)}
    end
  end

  defp clear_closed_schedule(current, status) when status in [:completed, :cancelled] do
    # The project write lock is also held by Scheduling. Include the node
    # itself and all descendants, even those that are already closed.
    ids = [current.project_id] |> Tree.load() |> Tree.descendants([current.id])

    Repo.update_all(
      from(r in Requirement, where: r.id in ^ids and not is_nil(r.planned_start_on)),
      set: [planned_start_on: nil]
    )

    :ok
  end

  defp clear_closed_schedule(_current, _status), do: :ok

  defp payload(requirement, entry) do
    %{
      "requirement_id" => requirement.id,
      "parent_id" => requirement.parent_id,
      "is_leaf" => entry.leaf_at_transition,
      "from_status" => to_string(entry.from_status),
      "to_status" => to_string(entry.to_status),
      "sequence" => entry.sequence,
      "occurred_at" => DateTime.to_iso8601(entry.occurred_at)
    }
  end
end
