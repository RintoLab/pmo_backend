defmodule RintoPMO.Requirements.Lifecycle do
  @moduledoc "Explicit, idempotent requirement state commands and their transactional log."
  import Ecto.Query

  alias RintoPMO.Actors.Actor
  alias RintoPMO.EventBus
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Requirement, StatusEntry, Tree}
  alias RintoPMO.Requirements.Scheduling.Reservations

  @closed Requirement.closed_statuses()
  @timed Requirement.timed_statuses()
  @max_minutes 2_147_483_647
  @command_fields ~w(command_id expected_sequence to_status minutes)
  @type channel :: :rest | :mcp
  @type outcome :: {:ok, map()} | {:error, atom()} | {:error, :validation_error, map()}

  def max_minutes, do: @max_minutes

  @spec transition(Ecto.UUID.t(), Actor.t(), channel(), map()) :: outcome()
  def transition(id, %Actor{} = actor, channel, attrs) do
    with {:ok, command} <- parse(attrs) do
      Repo.transact(fn ->
        lock_tree()
        current = Repo.get!(Requirement, id)
        apply_command(current, actor, channel, command)
      end)
    end
    |> unwrap_error()
  end

  defp unwrap_error({:error, {:validation_error, details}}),
    do: {:error, :validation_error, details}

  defp unwrap_error(result), do: result

  # All hierarchy, lifecycle and planning writers take this transaction lock
  # before reading the tree or locking individual requirements. Tracking reads
  # use the shared form so they can assemble a consistent snapshot.
  @doc false
  def lock_tree do
    true = Repo.in_transaction?()
    Repo.query!("SELECT pg_advisory_xact_lock(131, 2)")
    :ok
  end

  @doc false
  def lock_tree_for_read do
    true = Repo.in_transaction?()
    Repo.query!("SELECT pg_advisory_xact_lock_shared(131, 2)")
    :ok
  end

  @doc false
  def record_creation(requirement, actor_id, channel) do
    Repo.insert(%StatusEntry{
      requirement_id: requirement.id,
      actor_id: actor_id,
      sequence: 1,
      to_status: :backlog,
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

  defp parse(attrs) when is_map(attrs) do
    with :ok <- validate_fields(attrs),
         {:ok, id} <- parse_id(attrs["command_id"]),
         {:ok, expected} <- parse_sequence(attrs["expected_sequence"]),
         {:ok, next} <- parse_status(attrs["to_status"]),
         {:ok, minutes} <- parse_minutes(Map.fetch(attrs, "minutes")) do
      {:ok, %{id: id, expected: expected, next: next, minutes: minutes}}
    end
  end

  defp parse(_), do: invalid(:base, "must be an object")

  defp validate_fields(attrs) do
    if Map.keys(attrs) -- @command_fields == [],
      do: :ok,
      else:
        invalid(:base, "send only command_id, expected_sequence, to_status and optional minutes")
  end

  defp parse_id(id) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> invalid(:command_id, "must be a UUID")
    end
  end

  defp parse_id(_), do: invalid(:command_id, "must be a UUID")

  defp parse_sequence(value) when is_integer(value) and value >= 1, do: {:ok, value}
  defp parse_sequence(_), do: invalid(:expected_sequence, "must be a positive integer")

  defp parse_status(value) do
    case is_binary(value) && Ecto.Enum.cast_value(Requirement, :status, value) do
      {:ok, status} -> {:ok, status}
      _ -> invalid(:to_status, Requirement.status_values_message())
    end
  end

  defp parse_minutes(:error), do: {:ok, nil}

  defp parse_minutes({:ok, value}) when is_integer(value) and value in 0..@max_minutes,
    do: {:ok, value}

  defp parse_minutes(_), do: invalid(:minutes, "must be an integer from 0 to #{@max_minutes}")

  defp invalid(field, message), do: {:error, {:validation_error, %{field => [message]}}}

  defp apply_command(current, actor, channel, command) do
    case Repo.get_by(StatusEntry, requirement_id: current.id, command_id: command.id) do
      nil -> new_command(current, actor, channel, command)
      entry -> replay(entry, actor, command)
    end
  end

  defp replay(entry, actor, command) do
    if entry.sequence == command.expected + 1 and entry.actor_id == actor.id and
         entry.to_status == command.next and entry.reported_minutes == command.minutes do
      {:ok, StatusEntry.view(entry)}
    else
      {:error, :request_id_conflict}
    end
  end

  defp new_command(current, actor, channel, command) do
    with :ok <- writable(current),
         :ok <- expected_sequence(current, command),
         :ok <- validate_edge(current.status, command) do
      append(current, actor, channel, command, Tree.leaf?(current.id))
    end
  end

  def writable(%Requirement{archived_at: nil}), do: :ok

  def writable(%Requirement{}), do: {:error, :requirement_read_only}

  defp expected_sequence(%{status_sequence: n}, %{expected: n}), do: :ok
  defp expected_sequence(_, _), do: {:error, :requirement_version_conflict}

  defp validate_edge(status, %{next: status}), do: {:error, :invalid_requirement_transition}

  defp validate_edge(status, %{minutes: minutes})
       when not is_nil(minutes) and status not in @timed,
       do: invalid(:minutes, "can only be set when leaving in_design or in_progress")

  defp validate_edge(_status, _command), do: :ok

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
        source: to_string(channel),
        command_id: command.id,
        reported_minutes: command.minutes,
        leaf_at_transition: leaf?
      })

    with {:ok, _} <-
           current
           |> Ecto.Changeset.change(status: command.next, status_sequence: entry.sequence)
           |> Repo.update(),
         :ok <- clear_closed_schedule(current, command.next, leaf?),
         :ok <- EventBus.record_requirement_status(entry.id, payload(current, entry)) do
      {:ok, StatusEntry.view(entry)}
    end
  end

  defp clear_closed_schedule(current, status, true) when status in @closed,
    do: Reservations.clear([current.id])

  defp clear_closed_schedule(_current, _status, _leaf?), do: :ok

  defp payload(requirement, entry) do
    %{
      "requirement_id" => requirement.id,
      "parent_id" => requirement.parent_id,
      "is_leaf" => entry.leaf_at_transition,
      "from_status" => to_string(entry.from_status),
      "to_status" => to_string(entry.to_status),
      "sequence" => entry.sequence,
      "reported_minutes" => entry.reported_minutes,
      "occurred_at" => DateTime.to_iso8601(entry.occurred_at)
    }
  end
end
