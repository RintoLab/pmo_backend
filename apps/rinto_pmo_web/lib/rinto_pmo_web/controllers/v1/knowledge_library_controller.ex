defmodule RintoPMOWeb.V1.KnowledgeLibraryController do
  @moduledoc false
  use RintoPMOWeb, :controller

  alias RintoPMO.Cases.Access
  alias RintoPMO.Knowledge.{CaseDetails, Change, Facts, HabitManagement, Input, Labels, Skills}

  @tabs %{"habit" => :habit, "fact" => :fact, "skill" => :skill}
  @max_label_ids_bytes 50 * 37 - 1

  def show(conn, _params) do
    specs = specs(conn.query_params)
    known = Map.new(specs, fn {key, _} -> {to_string(key), key} end)

    query =
      Map.new(conn.query_params, fn {key, value} ->
        key = Map.get(known, key, key)
        {key, parse_query_value(key, value)}
      end)

    with :ok <- validate_revision_query(conn),
         {:ok, filters} <- Input.parse(query, specs),
         :ok <- validate_labels(filters),
         {:ok, view} <- load_view(conn, Map.fetch!(@tabs, filters.tab), filters) do
      conn |> put_resp_header("cache-control", "no-store") |> json(view)
    end
  end

  defp specs(query) do
    specs = [
      tab: {:enum, Map.keys(@tabs)},
      id: optional(:id),
      label_id: optional(:id),
      confirmed: optional(:boolean),
      archived: optional(:boolean)
    ]

    cond do
      is_map_key(@tabs, query["tab"]) and not Map.has_key?(query, "id") ->
        specs ++ [label_ids: optional(:ids), label_match: {:default, {:enum, ~w(any all)}, "any"}]

      query["tab"] in ["fact", "habit"] and Map.has_key?(query, "id") ->
        specs ++ [revision_id: optional(:id)]

      true ->
        specs
    end
  end

  defp validate_revision_query(conn) do
    count =
      Enum.count(URI.query_decoder(conn.query_string), fn {key, _} -> key == "revision_id" end)

    if count > 1 or (count == 1 and not is_binary(conn.query_params["revision_id"])) do
      Input.invalid(:revision_id, "must be a single revision UUID")
    else
      :ok
    end
  end

  defp load_view(conn, type, %{id: id} = filters)
       when type in [:fact, :habit] and not is_nil(id) do
    access = Access.web(conn.assigns.current_actor)
    CaseDetails.web(type, id, filters.revision_id, access, fn -> view(type, filters) end)
  end

  defp load_view(_, type, filters), do: view(type, filters)

  defp validate_labels(%{label_id: id, label_ids: ids}) when not is_nil(id) and not is_nil(ids),
    do: Input.invalid(:label_ids, "cannot be combined with label_id")

  defp validate_labels(_filters), do: :ok

  defp view(tab, %{id: nil} = filters) do
    with {:ok, rows} <- list(tab, filters) do
      {:ok, %{tab: tab, records: rows, labels: Labels.list()}}
    end
  end

  defp view(tab, %{id: id}) do
    with {:ok, record} <- record(tab, id),
         {:ok, labels} <- Labels.list_for(tab, id) do
      {:ok, %{tab: tab, detail: record, labels: labels, changes: Change.list(tab, id)}}
    end
  end

  defp list(:habit, filters), do: {:ok, HabitManagement.list(filters)}
  defp list(:fact, filters), do: Facts.management_list(filters)
  defp list(:skill, filters), do: {:ok, Skills.list(filters, true)}

  defp record(:habit, id), do: HabitManagement.show(id)
  defp record(:skill, id), do: Skills.show(id, true)

  defp record(:fact, id), do: Facts.management_show(%{id: id})

  defp optional(type), do: {:default, {:nullable, type}, nil}
  defp parse_query_value(key, "true") when key in [:confirmed, :archived], do: true
  defp parse_query_value(key, "false") when key in [:confirmed, :archived], do: false

  defp parse_query_value(:label_ids, value)
       when is_binary(value) and byte_size(value) <= @max_label_ids_bytes,
       do: String.split(value, ",")

  defp parse_query_value(:label_ids, _value), do: :invalid
  defp parse_query_value(_key, value), do: value
end
