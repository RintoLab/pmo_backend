defmodule RintoPMOWeb.V1.RequirementFilter do
  @moduledoc """
  Parses requirement list parameters.

  Ordering and parent scope are shared by the REST and MCP requirement lists. `parent_id` is a requirement id, `none` for roots, or `all` for every level. `sort` is `created`, `updated` or `priority`.
  """

  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.Requirement

  @statuses Map.new(Requirement.statuses(), &{Atom.to_string(&1), &1})
  @max_label_ids_bytes 50 * 37 - 1
  @type invalid :: {:error, :bad_request, map()}

  @spec parse(map()) :: {:ok, map()} | invalid()
  def parse(params) do
    with {:ok, sort} <- sort(params["sort"]),
         {:ok, parent_id} <- parent(params["parent_id"]) do
      {:ok, %{sort: sort, parent_id: parent_id}}
    end
  end

  @spec parse_list(map()) :: {:ok, map()} | invalid()
  def parse_list(params) do
    with {:ok, scope} <- parse(params),
         {:ok, fields} <- fields(params),
         {:ok, labels} <- labels(params),
         {:ok, page} <- pagination(params) do
      {:ok, scope |> Map.merge(fields) |> Map.merge(labels) |> Map.merge(page)}
    end
  end

  @doc "Parses the MCP filters, which also accept a list of statuses. REST stays single-valued."
  @spec parse_mcp_list(map()) :: {:ok, map()} | invalid()
  def parse_mcp_list(%{"status" => values} = params) when is_list(values) do
    with {:ok, statuses} <- status_list(values),
         {:ok, filters} <- parse_list(Map.delete(params, "status")) do
      {:ok, %{filters | status: statuses}}
    end
  end

  def parse_mcp_list(params), do: parse_list(params)

  @spec parse_candidate_scope(map()) :: {:ok, Ecto.UUID.t() | nil | :all} | invalid()
  def parse_candidate_scope(params),
    do: parent(Map.get(params, "parent_id", "all"))

  @doc "Checks the parent identifier on create; lifecycle eligibility is checked under lock."
  @spec validate_creation_parent(nil | String.t()) :: :ok | invalid()
  def validate_creation_parent(nil), do: :ok

  def validate_creation_parent(value) do
    with {:ok, _id} <- fetch_parent(value), do: :ok
  end

  defp fields(params) do
    with {:ok, name} <- name(params["name"]),
         {:ok, priority} <- optional_integer(params["priority"], 1..5, :priority),
         {:ok, status} <- status(params["status"]) do
      {:ok, %{name: name, priority: priority, status: status}}
    end
  end

  defp name(nil), do: {:ok, nil}

  defp name(value) when is_binary(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>) and String.length(value) <= 255 do
      case String.trim(value) do
        "" -> {:ok, nil}
        trimmed -> {:ok, trimmed}
      end
    else
      invalid(:name)
    end
  end

  defp name(_value), do: invalid(:name)

  defp status(nil), do: {:ok, nil}

  defp status(value) do
    case Map.fetch(@statuses, value) do
      {:ok, status} -> {:ok, status}
      :error -> invalid(:status)
    end
  end

  defp status_list([_ | _] = values) when length(values) <= map_size(@statuses) do
    statuses = Enum.map(values, &Map.get(@statuses, &1))
    if nil in statuses, do: invalid(:status), else: {:ok, Enum.uniq(statuses)}
  end

  defp status_list(_values), do: invalid(:status)

  defp labels(params) do
    with {:ok, ids} <- label_ids(params["label_ids"]),
         {:ok, mode} <- label_match(params["label_match"]) do
      {:ok, %{label_ids: ids, label_match: mode}}
    end
  end

  defp label_ids(nil), do: {:ok, []}

  defp label_ids(value) when is_binary(value) and byte_size(value) <= @max_label_ids_bytes do
    value
    |> String.split(",")
    |> Enum.reduce_while({:ok, []}, fn id, {:ok, ids} ->
      case textual_uuid(id) do
        {:ok, uuid} -> {:cont, {:ok, [uuid | ids]}}
        :error -> {:halt, invalid(:label_ids)}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.uniq(ids)}
      error -> error
    end
  end

  defp label_ids(_value), do: invalid(:label_ids)

  defp label_match(value) when value in [nil, "any"], do: {:ok, :any}
  defp label_match("all"), do: {:ok, :all}
  defp label_match(_value), do: invalid(:label_match)

  defp pagination(params) do
    with {:ok, limit} <- optional_integer(params["limit"], 1..100, :limit),
         {:ok, offset} <- optional_integer(params["offset"], 0..2_147_483_647, :offset) do
      if is_nil(limit) and not is_nil(offset) do
        {:error, :bad_request, %{offset: ["requires limit"]}}
      else
        {:ok, %{limit: limit, offset: offset || 0}}
      end
    end
  end

  defp optional_integer(nil, _range, _field), do: {:ok, nil}

  defp optional_integer(value, range, field) when is_binary(value) and byte_size(value) <= 10 do
    with {number, ""} <- Integer.parse(value),
         true <- number in range do
      {:ok, number}
    else
      _ -> invalid(field)
    end
  end

  defp optional_integer(_value, _range, field), do: invalid(field)

  defp textual_uuid(id) when byte_size(id) == 36, do: Ecto.UUID.cast(id)
  defp textual_uuid(_id), do: :error

  defp invalid(:status),
    do: {:error, :bad_request, %{status: [Requirement.status_values_message()]}}

  defp invalid(field), do: {:error, :bad_request, %{field => ["is invalid"]}}

  defp sort(value) when value in [nil, "created"], do: {:ok, :created}
  defp sort("updated"), do: {:ok, :updated}
  defp sort("priority"), do: {:ok, :priority}
  defp sort(_value), do: {:error, :bad_request, %{sort: ["is invalid"]}}

  defp parent(value) when value in [nil, "none"], do: {:ok, nil}
  defp parent("all"), do: {:ok, :all}

  defp parent(value), do: fetch_parent(value)

  defp fetch_parent(value) do
    with {:ok, id} <- requirement_id(value, :parent_id) do
      {:ok, Requirements.get_requirement!(id).id}
    end
  end

  defp requirement_id(value, field) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
