defmodule RintoPMOWeb.V1.KnowledgeLibraryController do
  @moduledoc false
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.{Change, Facts, Habits, Input, Labels, Skills}

  @tabs %{"habit" => :habit, "fact" => :fact, "skill" => :skill}

  def show(conn, _params) do
    specs = [
      tab: {:enum, Map.keys(@tabs)},
      id: optional(:id),
      label_id: optional(:id),
      confirmed: optional(:boolean),
      archived: optional(:boolean)
    ]

    known = Map.new(specs, fn {key, _} -> {to_string(key), key} end)

    query =
      Map.new(conn.query_params, fn {key, value} ->
        key = Map.get(known, key, key)
        {key, parse_boolean(key, value)}
      end)

    with {:ok, filters} <- Input.parse(query, specs),
         {:ok, view} <- view(Map.fetch!(@tabs, filters.tab), filters) do
      conn |> put_resp_header("cache-control", "no-store") |> json(view)
    end
  end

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

  defp list(:habit, filters), do: {:ok, Habits.list(filters)}
  defp list(:fact, filters), do: Facts.list_for_mcp(filters)
  defp list(:skill, %{label_id: label_id}), do: {:ok, Skills.list(label_id, true)}

  defp record(:habit, id), do: Habits.show(id)
  defp record(:skill, id), do: Skills.show(id, true)

  defp record(:fact, id) do
    with {:ok, record} <- Facts.show(%{id: id}), do: {:ok, Map.delete(record, :project_id)}
  end

  defp optional(type), do: {:default, {:nullable, type}, nil}
  defp parse_boolean(key, "true") when key in [:confirmed, :archived], do: true
  defp parse_boolean(key, "false") when key in [:confirmed, :archived], do: false
  defp parse_boolean(_key, value), do: value
end
