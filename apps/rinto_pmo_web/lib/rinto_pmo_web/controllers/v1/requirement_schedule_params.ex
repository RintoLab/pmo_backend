defmodule RintoPMOWeb.V1.RequirementScheduleParams do
  @moduledoc false

  alias RintoPMO.Calendar
  alias RintoPMOWeb.V1.ScheduleParams

  def week_window(params) do
    with {:ok, from} <- date(Map.get(params, "from", Date.to_iso8601(Date.utc_today())), "from"),
         {:ok, to} <- date(Map.get(params, "to", Date.to_iso8601(from)), "to"),
         :ok <- validate_range(from, to, "to") do
      {:ok, {Calendar.monday_of(from), Date.add(Calendar.monday_of(to), 6)}}
    end
  end

  def list_window(%{"scheduled_from" => left, "scheduled_to" => right}) do
    with {:ok, from} <- date(left, "scheduled_from"),
         {:ok, to} <- date(right, "scheduled_to"),
         :ok <- validate_range(from, to, "scheduled_to") do
      {:ok, {from, to}}
    end
  end

  def list_window(params) do
    if Map.has_key?(params, "scheduled_from") or Map.has_key?(params, "scheduled_to"),
      do: invalid("scheduled_to", "supply scheduled_from and scheduled_to together"),
      else: {:ok, nil}
  end

  defp date(value, field) when is_binary(value) and byte_size(value) == 10 do
    case Date.from_iso8601(value) do
      {:ok, %Date{year: year} = day} when year > 0 -> {:ok, day}
      _ -> invalid(field, "must be an ISO 8601 date")
    end
  end

  defp date(_value, field), do: invalid(field, "must be an ISO 8601 date")

  defp validate_range(from, to, end_field) do
    weeks = ScheduleParams.max_weeks(:schedule)
    monday_distance = Date.diff(Calendar.monday_of(to), Calendar.monday_of(from))

    cond do
      Date.before?(to, from) -> invalid(end_field, "must not be before the start date")
      monday_distance >= weeks * 7 -> invalid(end_field, "must cover at most #{weeks} weeks")
      true -> :ok
    end
  end

  defp invalid(field, message), do: {:error, :bad_request, %{field => [message]}}
end
