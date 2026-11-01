defmodule RintoPMOWeb.V1.CalibrationController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Calibration
  alias RintoPMOWeb.V1.ScheduleParams

  # Two years. The window is over finished work, so unlike `/schedule` there is
  # no projection-of-a-projection to guard against -- but a chart of a hundred
  # weeks is not read, and the limit keeps one accidental request from summing
  # the whole table.
  @max_weeks 104

  @doc """
  How the estimates compared with what actually happened.

  Both groupings in one response. They answer the same question from two
  sides -- is the arithmetic holding week to week, and is the story-point
  ladder meaning anything -- and a client that had to make two calls would
  show two windows that could disagree.

  `from` defaults to twelve weeks back and `to` to today, which is the span a
  calibration is actually read over: long enough to have finished work in it,
  short enough that the estimator being checked is the current one.
  """
  def index(conn, params) do
    with {:ok, to} <- ScheduleParams.date(params, "to", Date.utc_today()),
         {:ok, from} <- ScheduleParams.date(params, "from", Date.add(to, -7 * 12)),
         {:ok, project_id} <- ScheduleParams.project(params),
         :ok <- ScheduleParams.validate_order(from, to),
         :ok <- ScheduleParams.validate_span(from, to, @max_weeks) do
      render(conn, :index,
        weeks: Calibration.weeks(from, to, project_id),
        difficulty: Calibration.by_difficulty(from, to, project_id)
      )
    end
  end
end
