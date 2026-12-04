defmodule RintoPMO.Requirements.Tracking do
  @moduledoc "Read models for work logs, comparable forecasts and leaf-only rollups."
  import Ecto.Query

  alias RintoPMO.Projects.Project
  alias RintoPMO.Repo

  alias RintoPMO.Requirements.{
    EstimateRequest,
    Estimates,
    Lifecycle,
    Requirement,
    StatusEntry,
    Timeline,
    Tree
  }

  def status_log(id) do
    read(id, fn requirement ->
      entries = Lifecycle.entries(id)
      cutoff = Lifecycle.cutoff(entries)

      %{
        requirement_id: requirement.id,
        status: requirement.status,
        status_sequence: requirement.status_sequence,
        scope_revision: requirement.scope_revision,
        as_of: cutoff,
        effective_minutes: effective_minutes(entries, cutoff),
        entries: Enum.map(entries, &StatusEntry.view/1)
      }
    end)
  end

  def history(id) do
    read(id, fn requirement ->
      entries = Lifecycle.entries(id)
      requests = Estimates.for_requirements([id])

      snapshots =
        for request <- requests, request.state == :succeeded, do: paired(request, entries)

      %{requirement_id: requirement.id, snapshots: snapshots, calibration: calibration(snapshots)}
    end)
  end

  def summary(id) do
    read(id, fn requirement -> summaries_for([requirement])[id] end)
  end

  def summaries([]), do: %{}

  def summaries(requirements) do
    {:ok, result} =
      Repo.transact(fn ->
        lock_projects(Enum.map(requirements, & &1.project_id))
        {:ok, summaries_for(requirements)}
      end)

    result
  end

  defp read(id, fun) do
    Repo.transact(fn ->
      project_id = Repo.get!(Requirement, id).project_id
      lock_projects([project_id])
      {:ok, fun.(Repo.get!(Requirement, id))}
    end)
  end

  defp lock_projects(ids) do
    Repo.all(
      from p in Project, where: p.id in ^ids, order_by: p.id, lock: "FOR SHARE", select: p.id
    )
  end

  defp summaries_for(requirements) do
    all = Tree.load(Enum.map(requirements, & &1.project_id))
    rows = Map.new(all, &{&1.id, &1})
    children = all |> Enum.reject(& &1.archived_at) |> Enum.group_by(& &1.parent_id)
    trees = Map.new(requirements, fn r -> {r.id, leaves(children, rows[r.id])} end)
    ids = trees |> Map.values() |> List.flatten() |> Enum.map(& &1.id) |> Enum.uniq()

    log =
      Repo.all(
        from e in StatusEntry,
          where: e.requirement_id in ^ids,
          order_by: [e.requirement_id, e.sequence]
      )
      |> Enum.group_by(& &1.requirement_id)

    requests = ids |> Estimates.for_requirements() |> Enum.group_by(& &1.requirement_id)

    cutoff =
      Lifecycle.cutoff(Enum.max_by(Map.values(log), &last_event_time/1, DateTime, fn -> [] end))

    leaf_views =
      Map.new(ids, fn id ->
        {id, leaf_view(rows[id], Map.get(log, id, []), Map.get(requests, id, []), cutoff)}
      end)

    Map.new(requirements, fn r ->
      leaves = trees[r.id]

      view =
        if Map.get(children, r.id, []) == [],
          do: leaf_views[r.id],
          else: aggregate(leaves, leaf_views, cutoff)

      {r.id, view}
    end)
  end

  defp last_event_time(entries), do: List.last(entries).occurred_at

  defp leaves(children, node) do
    case Map.get(children, node.id, []) do
      [] -> [node]
      nodes -> Enum.flat_map(nodes, &leaves(children, &1))
    end
  end

  defp leaf_view(requirement, entries, requests, cutoff) do
    latest = List.last(entries)
    effective = Timeline.effective_microseconds(entries, cutoff)
    open? = Tree.open?(requirement)
    selected = current_estimate(requirement, entries, requests, open?)

    %{
      kind: :leaf,
      as_of: cutoff,
      status_since: if(latest, do: latest.occurred_at, else: nil),
      effective_minutes: Timeline.minutes(effective),
      remaining_minutes: remaining(open?, selected, effective),
      current_estimate: if(selected, do: EstimateRequest.view(selected), else: nil),
      latest_request: request_state(List.last(requests))
    }
  end

  defp current_estimate(requirement, entries, requests, open?) do
    last_completed = entries |> Enum.reverse() |> Enum.find(&(&1.to_status == :completed))
    completed_seq = if last_completed, do: last_completed.sequence, else: 0

    requests
    |> Enum.reverse()
    |> Enum.find(fn r ->
      r.state == :succeeded and r.current_at_submission and
        r.scope_revision == requirement.scope_revision and
        (not open? or r.status_sequence > completed_seq)
    end)
  end

  defp remaining(false, _selected, _effective), do: 0
  defp remaining(true, nil, _effective), do: nil

  defp remaining(true, selected, effective) do
    elapsed = Timeline.minutes(effective - selected.effective_microseconds)
    max(0, selected.result["estimated_minutes"] - elapsed)
  end

  defp request_state(nil), do: nil
  defp request_state(r), do: Map.take(r, [:id, :state, :attempt, :failure_reason])

  defp aggregate(leaves, views, cutoff) do
    %{
      kind: :aggregate,
      as_of: cutoff,
      total_leaves: length(leaves),
      completed_leaves: Enum.count(leaves, &(&1.status == :completed)),
      cancelled_leaves: Enum.count(leaves, &(&1.status == :cancelled)),
      missing_estimates: Enum.count(leaves, &is_nil(views[&1.id].remaining_minutes)),
      remaining_minutes: Enum.sum_by(leaves, &(views[&1.id].remaining_minutes || 0)),
      effective_minutes: Enum.sum_by(leaves, &views[&1.id].effective_minutes)
    }
  end

  defp paired(request, entries) do
    completion =
      Enum.find(entries, &(&1.sequence > request.status_sequence and &1.to_status == :completed))

    comparison =
      case completion do
        nil ->
          %{state: :awaiting_completion}

        %{scope_revision: revision, leaf_at_transition: true}
        when revision == request.scope_revision ->
          actual =
            Timeline.effective_microseconds(entries, completion.occurred_at) -
              request.effective_microseconds

          minutes = Timeline.minutes(actual)

          %{
            state: :comparable,
            completion_sequence: completion.sequence,
            actual_minutes: minutes,
            error_minutes: request.result["estimated_minutes"] - minutes
          }

        _ ->
          %{
            state: :incomparable,
            reason: :scope_changed,
            completion_sequence: completion.sequence
          }
      end

    %{snapshot: EstimateRequest.view(request), comparison: comparison}
  end

  defp calibration(snapshots) do
    snapshots
    |> Enum.filter(&(&1.comparison.state == :comparable))
    |> Enum.group_by(
      &{&1.snapshot.kind, &1.snapshot.result["skill_version"]},
      & &1.comparison.error_minutes
    )
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {{kind, version}, errors} ->
      count = length(errors)

      %{
        kind: kind,
        skill_version: version,
        sample_count: count,
        mean_error_minutes: Enum.sum(errors) / count,
        mean_absolute_error_minutes: Enum.sum_by(errors, &abs/1) / count
      }
    end)
  end

  defp effective_minutes(entries, cutoff) do
    entries |> Timeline.effective_microseconds(cutoff) |> Timeline.minutes()
  end
end
