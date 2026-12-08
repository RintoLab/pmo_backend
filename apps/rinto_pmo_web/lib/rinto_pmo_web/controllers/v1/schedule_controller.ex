defmodule RintoPMOWeb.V1.ScheduleController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Calendar
  alias RintoPMO.Schedule
  alias RintoPMOWeb.V1.ScheduleParams

  @doc """
  What each week from `from` to `to` holds, and what did not fit.

  Both parameters are dates, and the week each falls in is what is planned.
  `from` defaults to today and `to` to `from`, so the bare endpoint answers
  "this week".

  Weeks earlier than the current one are never returned. The plan is a
  forecast; what already happened is on the tasks themselves.
  """
  def index(conn, params) do
    with {:ok, from} <- ScheduleParams.date(params, "from", Date.utc_today()),
         {:ok, to} <- ScheduleParams.date(params, "to", from),
         :ok <- ScheduleParams.validate_span(from, to, ScheduleParams.max_weeks(:schedule)) do
      render(conn, :index, weeks: Schedule.pack(from, to))
    end
  end

  @doc """
  What was actually worked between `from` and `to`.

  The counterpart to `index/2`, and deliberately a separate endpoint rather
  than a flag on it: one is a forecast the packer computes, the other is what
  the clocks recorded, and a client that could ask for "both" would get one
  shape carrying two kinds of claim.

  `from` defaults to the Monday of the current week and `to` to today, so the
  bare endpoint answers "what has happened this week so far".
  """
  def history(conn, params) do
    with {:ok, from} <- ScheduleParams.date(params, "from", Calendar.current_week()),
         {:ok, to} <- ScheduleParams.date(params, "to", Date.utc_today()) do
      render(conn, :history, records: Schedule.history(from, to))
    end
  end
end
