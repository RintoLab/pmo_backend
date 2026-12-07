defmodule RintoPMOWeb.V1.RequirementScheduleParams do
  @moduledoc false

  alias RintoPMO.Calendar
  alias RintoPMOWeb.V1.ScheduleParams

  def week_window(%{"weeks" => _} = params, _today)
      when is_map_key(params, "from") or is_map_key(params, "to"),
      do: invalid("weeks", "omit from and to when using weeks")

  def week_window(%{"weeks" => raw}, today) do
    limit = ScheduleParams.max_weeks(:schedule)

    case parse_weeks(raw) do
      weeks when weeks in 1..limit//1 ->
        start = Calendar.monday_of(today)
        {:ok, {start, Date.add(start, weeks * 7 - 1)}}

      _ ->
        invalid("weeks", "must be an integer between 1 and #{limit}")
    end
  end

  def week_window(params, today) do
    with {:ok, from} <- date(Map.get(params, "from", Date.to_iso8601(today)), "from"),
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

  defp parse_weeks(value) when is_binary(value) do
    case Integer.parse(value) do
      {count, ""} -> count
      _ -> nil
    end
  end

  defp parse_weeks(_value), do: nil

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
