defmodule RintoPMO.Requirements.Scheduling.Reservations do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Calendar
  alias RintoPMO.Projects.Project
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Requirements.Scheduling.{Allocation, Placement}

  @search_days 52 * 7
  @last_day ~D[9999-12-31]

  # Project locks protect eligibility, but capacity is shared across projects.
  # All schedule writes take the project lock first, then this transaction lock.
  def lock do
    true = Repo.in_transaction?()
    Repo.query!("SELECT pg_advisory_xact_lock(131, 1)")
    :ok
  end

  def availability(from, except_id \\ nil) do
    to = Date.add(from, min(@search_days - 1, Date.diff(@last_day, from)))

    used =
      from
      |> window(to)
      |> omit(except_id)
      |> group_by([a], a.day)
      |> select([a], {a.day, sum(a.minutes)})
      |> Repo.all()
      |> Map.new()

    %{calendar: Calendar.load(from, to), days: Date.range(from, to), used: used}
  end

  defp window(from, to) do
    from a in Allocation,
      join: r in Requirement,
      on: r.id == a.requirement_id,
      join: p in Project,
      on: p.id == r.project_id and p.status == :active,
      where: a.day >= ^from and a.day <= ^to
  end

  defp omit(query, nil), do: query
  defp omit(query, id), do: where(query, [a], a.requirement_id != ^id)

  def list(from, to) do
    from
    |> window(to)
    |> order_by([a], [a.day, a.requirement_id])
    |> select([a], map(a, [:requirement_id, :day, :minutes]))
    |> Repo.all()
  end

  def replace(id, start, slots) do
    delete([id])
    Repo.update_all(from(r in Requirement, where: r.id == ^id), set: [planned_start_on: start])
    Repo.insert_all(Allocation, Enum.map(slots, &Map.put(&1, :requirement_id, id)))
    :ok
  end

  def clear(ids) do
    lock()
    delete(ids)

    Repo.update_all(
      from(r in Requirement, where: r.id in ^ids and not is_nil(r.planned_start_on)),
      set: [planned_start_on: nil]
    )

    :ok
  end

  defp delete(ids), do: Repo.delete_all(from a in Allocation, where: a.requirement_id in ^ids)

  def reestimate(%Requirement{planned_start_on: nil}, _minutes), do: :ok

  def reestimate(%Requirement{id: id, planned_start_on: start}, minutes) do
    lock()

    case Placement.find(availability(start, id), minutes) do
      {:ok, slots} -> replace(id, start, slots)
      :no_capacity -> {:error, :schedule_no_capacity}
    end
  end
end
