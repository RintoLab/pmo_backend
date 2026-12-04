defmodule RintoPMO.Requirements.Estimates do
  @moduledoc "Human-requested, externally estimated leaf forecasts with frozen inputs."
  import Ecto.Query
  import Ecto.Changeset

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{EstimateRequest, Lifecycle, Requirement, Timeline, Tree}

  @open Requirement.open_statuses()

  def request(id, %Actor{source: :human} = caller, attrs) do
    with {:ok, command} <- request_command(attrs) do
      locked(id, &store_or_replay(&1, caller, command))
    end
  end

  def request(_, %Actor{}, _), do: {:error, :requirement_actor_forbidden}

  def get(id, request_id) do
    case Repo.get_by(EstimateRequest, id: request_id, requirement_id: id) do
      nil -> {:error, :not_found}
      request -> {:ok, EstimateRequest.view(request)}
    end
  end

  def retry(id, request_id, %Actor{source: :human}, %{"expected_attempt" => attempt})
      when is_integer(attempt) and attempt > 0 do
    locked_request(id, request_id, fn requirement, request ->
      with :ok <- Lifecycle.writable(requirement) do
        retry_attempt(request, attempt)
      end
    end)
  end

  def retry(_, _, %Actor{source: :human}, _), do: {:error, :validation_error}
  def retry(_, _, %Actor{}, _), do: {:error, :requirement_actor_forbidden}

  def resolve(id, request_id, %Actor{source: :multica} = caller, %{"attempt" => attempt} = attrs)
      when is_integer(attempt) and attempt > 0 do
    with {:ok, resolution} <- parse_resolution(attrs) do
      locked_request(id, request_id, &resolve_if_writable(&1, &2, caller, attempt, resolution))
    end
  end

  def resolve(_, _, %Actor{source: :multica}, _), do: {:error, :validation_error}
  def resolve(_, _, %Actor{}, _), do: {:error, :requirement_actor_forbidden}

  def for_requirements(ids) do
    Repo.all(
      from e in EstimateRequest,
        where: e.requirement_id in ^ids,
        order_by: [asc: e.cutoff_at, asc: e.id]
    )
  end

  defp request_command(%{
         "request_id" => id,
         "kind" => kind,
         "expected_sequence" => seq,
         "expected_scope_revision" => rev
       })
       when kind in ["initial", "reestimate"] and is_integer(seq) and seq > 0 and
              is_integer(rev) and rev > 0 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        {:ok, %{id: uuid, kind: String.to_existing_atom(kind), sequence: seq, revision: rev}}

      :error ->
        {:error, :validation_error}
    end
  end

  defp request_command(_), do: {:error, :validation_error}

  defp locked(id, fun) do
    Repo.transact(fn ->
      Lifecycle.lock_project_for(id)
      fun.(Repo.get!(Requirement, id))
    end)
  end

  defp locked_request(id, request_id, fun) do
    locked(id, fn requirement ->
      case Repo.get_by(EstimateRequest, id: request_id, requirement_id: id) do
        nil -> {:error, :not_found}
        request -> fun.(requirement, request)
      end
    end)
  end

  defp store_or_replay(requirement, caller, command) do
    case Repo.get(EstimateRequest, command.id) do
      nil -> new_request(requirement, caller, command)
      stored -> replay_request(stored, requirement, caller, command)
    end
  end

  defp replay_request(stored, requirement, caller, command) do
    if stored.requirement_id == requirement.id and stored.requested_by == caller.id and
         stored.kind == command.kind and stored.status_sequence == command.sequence and
         stored.scope_revision == command.revision do
      {:ok, EstimateRequest.view(stored)}
    else
      {:error, :request_id_conflict}
    end
  end

  defp new_request(requirement, caller, command) do
    with :ok <- Lifecycle.writable(requirement),
         :ok <- matches_version(requirement, command),
         :ok <- require_leaf(requirement) do
      entries = Lifecycle.entries(requirement.id)
      previous = for_requirements([requirement.id])

      with :ok <- eligible(requirement, command.kind, entries, previous) do
        store_request(requirement, caller, command, entries)
      end
    end
  end

  defp matches_version(%{status_sequence: seq, scope_revision: rev}, %{
         sequence: seq,
         revision: rev
       }),
       do: :ok

  defp matches_version(_, _), do: {:error, :requirement_version_conflict}

  defp require_leaf(requirement) do
    if Tree.leaf?(requirement.id), do: :ok, else: {:error, :requirement_not_leaf}
  end

  defp eligible(requirement, kind, entries, previous) do
    if Enum.any?(previous, &(&1.state == :pending)) do
      {:error, :requirement_estimate_pending}
    else
      estimate_stage(requirement, kind, entries, previous)
    end
  end

  defp estimate_stage(requirement, :initial, entries, previous) do
    first_exit =
      Enum.find(entries, &(&1.from_status == :analyzing and &1.to_status == :waiting_execution))

    if first_exit && first_exit.sequence == requirement.status_sequence &&
         Enum.all?(previous, &(&1.kind != :initial)),
       do: :ok,
       else: {:error, :invalid_requirement_estimate}
  end

  defp estimate_stage(requirement, :reestimate, _entries, previous) do
    if requirement.status in @open and Enum.any?(previous, &(&1.state == :succeeded)),
      do: :ok,
      else: {:error, :invalid_requirement_estimate}
  end

  defp store_request(requirement, caller, command, entries) do
    cutoff = Lifecycle.cutoff(entries)

    %EstimateRequest{
      id: command.id,
      requirement_id: requirement.id,
      requested_by: caller.id,
      kind: command.kind,
      state: :pending,
      attempt: 1,
      scope_revision: requirement.scope_revision,
      status_sequence: requirement.status_sequence,
      cutoff_at: cutoff,
      effective_microseconds: Timeline.effective_microseconds(entries, cutoff),
      input: %{
        "title" => requirement.title,
        "description" => requirement.description,
        "status" => to_string(requirement.status)
      }
    }
    |> change()
    |> unique_constraint(:id, name: :requirement_estimate_requests_pkey)
    |> Repo.insert()
    |> case do
      {:error, %Ecto.Changeset{errors: [id: _]}} -> {:error, :request_id_conflict}
      result -> view_result(result)
    end
  end

  defp retry_attempt(%{state: :pending, attempt: current} = request, attempt)
       when current == attempt + 1,
       do: {:ok, EstimateRequest.view(request)}

  defp retry_attempt(%{state: :failed, attempt: attempt} = request, attempt) do
    if Repo.exists?(
         from e in EstimateRequest,
           where: e.requirement_id == ^request.requirement_id and e.state == :pending
       ) do
      {:error, :requirement_estimate_pending}
    else
      request
      |> change(
        state: :pending,
        attempt: attempt + 1,
        failure_reason: nil,
        resolved_at: nil,
        estimated_by: nil
      )
      |> Repo.update()
      |> view_result()
    end
  end

  defp retry_attempt(_, _), do: {:error, :requirement_version_conflict}

  defp parse_resolution(%{"state" => "failed", "reason" => reason}) do
    if text?(reason, 2_000), do: {:ok, {:failed, reason}}, else: {:error, :validation_error}
  end

  defp parse_resolution(%{"state" => "succeeded", "result" => result}) do
    case valid_result(result) do
      {:ok, value} -> {:ok, {:succeeded, value}}
      :error -> {:ok, {:failed, "invalid_estimate_result"}}
    end
  end

  defp parse_resolution(_), do: {:error, :validation_error}

  defp valid_result(
         %{
           "estimated_minutes" => minutes,
           "reference_snapshot_ids" => refs
         } = result
       )
       when is_integer(minutes) and minutes >= 0 and is_list(refs) and length(refs) <= 30 do
    fields = [
      {"difficulty", 255},
      {"rationale", 16_384},
      {"uncertainty", 16_384},
      {"skill_version", 255}
    ]

    with {:ok, ids} <- reference_ids(refs),
         true <- Enum.all?(fields, fn {field, size} -> text?(result[field], size) end) do
      {:ok,
       result
       |> Map.take(["estimated_minutes" | Enum.map(fields, &elem(&1, 0))])
       |> Map.put("reference_snapshot_ids", ids)}
    else
      _ -> :error
    end
  end

  defp valid_result(_), do: :error

  defp reference_ids(refs) do
    ids = for ref <- refs, {:ok, id} <- [Ecto.UUID.cast(ref)], do: id

    if length(ids) == length(refs) and length(Enum.uniq(ids)) == length(ids),
      do: {:ok, ids},
      else: :error
  end

  defp text?(text, max) do
    is_binary(text) and byte_size(text) in 1..max and String.trim(text) != "" and
      not String.contains?(text, <<0>>)
  end

  defp resolve_if_writable(requirement, request, caller, attempt, resolution) do
    with :ok <- Lifecycle.writable(requirement) do
      resolve_attempt(requirement, request, caller, attempt, resolution)
    end
  end

  defp resolve_attempt(_, %{attempt: attempt}, _, submitted, _) when attempt != submitted,
    do: {:error, :requirement_version_conflict}

  defp resolve_attempt(requirement, request, caller, _attempt, resolution) do
    resolution = validate_references(request, resolution)

    case {request.state, resolution} do
      {:pending, {:succeeded, result}} ->
        save_result(requirement, request, caller, result)

      {:pending, {:failed, reason}} ->
        save_failure(request, caller, reason)

      {:succeeded, {:succeeded, result}}
      when request.result == result and request.estimated_by == caller.id ->
        {:ok, EstimateRequest.view(request)}

      {:failed, {:failed, reason}}
      when request.failure_reason == reason and request.estimated_by == caller.id ->
        {:ok, EstimateRequest.view(request)}

      _ ->
        {:error, :request_id_conflict}
    end
  end

  defp validate_references(request, {:succeeded, %{"reference_snapshot_ids" => ids}} = resolution) do
    valid =
      Repo.aggregate(
        from(e in EstimateRequest,
          where:
            e.id in ^ids and e.state == :succeeded and
              e.resolved_at <= ^request.cutoff_at
        ),
        :count
      )

    if valid == length(ids), do: resolution, else: {:failed, "invalid_reference_snapshots"}
  end

  defp validate_references(_, resolution), do: resolution

  defp save_result(requirement, request, caller, result) do
    current? =
      requirement.scope_revision == request.scope_revision and
        requirement.status_sequence == request.status_sequence and Tree.leaf?(requirement.id)

    request
    |> change(
      state: :succeeded,
      result: result,
      current_at_submission: current?,
      resolved_at: DateTime.utc_now(),
      estimated_by: caller.id
    )
    |> Repo.update()
    |> view_result()
  end

  defp save_failure(request, caller, reason) do
    request
    |> change(
      state: :failed,
      failure_reason: reason,
      resolved_at: DateTime.utc_now(),
      estimated_by: caller.id
    )
    |> Repo.update()
    |> view_result()
  end

  defp view_result({:ok, request}), do: {:ok, EstimateRequest.view(request)}
  defp view_result(error), do: error
end
