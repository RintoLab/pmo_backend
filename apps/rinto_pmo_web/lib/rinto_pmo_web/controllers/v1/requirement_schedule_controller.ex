defmodule RintoPMOWeb.V1.RequirementScheduleController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Calendar
  alias RintoPMO.Requirements.Scheduling
  alias RintoPMOWeb.V1.RequirementScheduleParams

  def index(conn, params) do
    today = Calendar.planning_today()

    with {:ok, {from, to}} <- RequirementScheduleParams.week_window(params, today) do
      weeks =
        from
        |> Scheduling.plan(to)
        |> Enum.chunk_every(7)
        |> Enum.map(&summarize_week/1)

      json(conn, %{data: weeks, today: today})
    end
  end

  def create(conn, %{"id" => id}) do
    with {:ok, result} <- Scheduling.request(id, conn.body_params),
         do: json(conn, %{data: result})
  end

  def update(conn, %{"id" => id}) do
    with {:ok, result} <- Scheduling.reschedule(id, conn.body_params),
         do: json(conn, %{data: result})
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, :removed} <- Scheduling.remove(id), do: send_resp(conn, :no_content, "")
  end

  defp summarize_week([first | _] = days) do
    %{
      week: Calendar.monday_of(first.day),
      capacity: Enum.sum_by(days, & &1.capacity),
      allocated: Enum.sum_by(days, & &1.allocated),
      conflict_minutes: Enum.sum_by(days, & &1.conflict_minutes),
      calendar_known: Enum.all?(days, & &1.calendar_known),
      days: days
    }
  end
end
