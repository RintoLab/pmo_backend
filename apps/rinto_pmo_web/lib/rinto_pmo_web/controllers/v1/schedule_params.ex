defmodule RintoPMOWeb.V1.ScheduleParams do
  @moduledoc """
  Reads the date window and project scope shared by the schedule, history and
  calibration endpoints.

  The three differ in their defaults and in how long a window they accept, so
  this module supplies the pieces rather than one `parse/1`: each caller
  chooses its defaults and whether it also requires the window to run
  forwards. What is shared is the parsing, the wording of every refusal and
  the longest window each endpoint accepts (`max_weeks/1`) -- the parts that
  must not drift between REST and MCP.
  """

  alias RintoPMO.Calendar

  # A year. Not a performance limit -- the walk is cheap -- but a limit on how
  # far a forecast is worth reading: every week further out is a projection of
  # a projection, and asking for a hundred of them is a client bug rather than
  # a question.
  @schedule_max_weeks 52

  # Two years. The window is over finished work, so unlike `/schedule` there is
  # no projection-of-a-projection to guard against -- but a chart of a hundred
  # weeks is not read, and the limit keeps one accidental request from summing
  # the whole table.
  @calibration_max_weeks 104

  @doc "The longest window, in weeks, that `/schedule` or `/calibration` accepts."
  @spec max_weeks(:schedule | :calibration) :: pos_integer()
  def max_weeks(:schedule), do: @schedule_max_weeks
  def max_weeks(:calibration), do: @calibration_max_weeks

  @spec date(map(), String.t(), Date.t()) ::
          {:ok, Date.t()} | {:error, :bad_request, map()}
  def date(params, name, default) do
    case Map.get(params, name) do
      nil ->
        {:ok, default}

      value ->
        case Date.from_iso8601(value) do
          {:ok, date} -> {:ok, date}
          {:error, _reason} -> {:error, :bad_request, %{name => ["must be an ISO 8601 date"]}}
        end
    end
  end

  @spec project(map()) :: {:ok, UUIDv7.t() | nil} | {:error, :bad_request, map()}
  def project(params) do
    case Map.get(params, "project_id") do
      nil ->
        {:ok, nil}

      value ->
        case UUIDv7.cast(value) do
          {:ok, id} -> {:ok, id}
          :error -> {:error, :bad_request, %{"project_id" => ["is invalid"]}}
        end
    end
  end

  @spec validate_span(Date.t(), Date.t(), pos_integer()) ::
          :ok | {:error, :bad_request, map()}
  def validate_span(from, to, max_weeks) do
    weeks = Calendar.weeks(Calendar.monday_of(from), Calendar.monday_of(to))

    if length(weeks) > max_weeks do
      {:error, :bad_request, %{"to" => ["must be at most #{max_weeks} weeks after from"]}}
    else
      :ok
    end
  end

  @doc "Refuses a window that ends before it starts; calibration is the caller that needs it."
  @spec validate_order(Date.t(), Date.t()) :: :ok | {:error, :bad_request, map()}
  def validate_order(from, to) do
    if Date.after?(from, to) do
      {:error, :bad_request, %{"from" => ["must not be after to"]}}
    else
      :ok
    end
  end
end
