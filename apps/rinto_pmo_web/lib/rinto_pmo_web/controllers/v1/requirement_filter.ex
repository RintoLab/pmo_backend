defmodule RintoPMOWeb.V1.RequirementFilter do
  @moduledoc """
  Reads a requirement list's ordering and parent scope out of request parameters.

  Shared by `RintoPMOWeb.V1.RequirementController` and the MCP requirement
  tools. `parent_id` is a requirement id, `none` for roots, or `all` for every
  level; `sort` is `created`, `updated` or `priority`. Which requirement ids
  belong to the chosen project is resolved here, so a parent outside it is a
  `404` on both channels rather than an empty list on one.
  """

  alias RintoPMO.Projects.Project
  alias RintoPMO.Requirements

  @type project :: Project.t() | :all

  @spec parse(project(), map()) :: {:ok, map()} | {:error, :bad_request, map()}
  def parse(project, params) do
    with {:ok, sort} <- sort(params["sort"]),
         {:ok, parent_id} <- parent(project, params["parent_id"]) do
      {:ok, %{sort: sort, parent_id: parent_id}}
    end
  end

  defp sort(value) when value in [nil, "created"], do: {:ok, :created}
  defp sort("updated"), do: {:ok, :updated}
  defp sort("priority"), do: {:ok, :priority}
  defp sort(_value), do: {:error, :bad_request, %{sort: ["is invalid"]}}

  defp parent(_project, value) when value in [nil, "none"], do: {:ok, nil}
  defp parent(_project, "all"), do: {:ok, :all}

  defp parent(:all, value) do
    with {:ok, id} <- requirement_id(value, :parent_id) do
      {:ok, Requirements.get_requirement!(id).id}
    end
  end

  defp parent(project, value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, Requirements.get_requirement!(project, id).id}
      :error -> {:error, :bad_request, %{parent_id: ["is invalid"]}}
    end
  end

  defp requirement_id(value, field) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
