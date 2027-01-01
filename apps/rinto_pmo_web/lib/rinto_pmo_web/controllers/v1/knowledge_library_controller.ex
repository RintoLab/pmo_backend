defmodule RintoPMOWeb.V1.KnowledgeLibraryController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.{Input, LibraryProjection}
  alias RintoPMO.Reviews.Authority
  alias RintoPMOWeb.{Endpoint, Plugs.ActorToken}

  @tabs %{"habit" => :habit, "fact" => :fact}
  @max_label_ids_bytes 50 * 37 - 1
  @management_salt "knowledge-library-management:v1"

  def show(conn, _params) do
    specs = specs(conn.query_params)
    known = Map.new(specs, fn {key, _} -> {to_string(key), key} end)

    query =
      Map.new(conn.query_params, fn {key, value} ->
        key = Map.get(known, key, key)
        {key, parse_query_value(key, value)}
      end)

    with {:ok, filters} <- Input.parse(query, specs),
         :ok <- validate_labels(filters),
         {:ok, view} <- view(conn, Map.fetch!(@tabs, filters.tab), filters) do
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

    specs =
      if query["tab"] in ["fact", "habit"] do
        specs ++
          [
            projection: optional({:enum, ~w(management)}),
            cursor: optional({:text, 2048}),
            limit: {:default, {:integer, 1..50}, 20}
          ]
      else
        specs
      end

    if is_map_key(@tabs, query["tab"]) and not Map.has_key?(query, "id") do
      specs ++
        [
          sort: optional({:enum, ~w(revision_desc)}),
          offset: optional({:integer, 0..2_147_483_647}),
          label_ids: optional(:ids),
          label_match: {:default, {:enum, ~w(any all)}, "any"}
        ]
    else
      specs
    end
  end

  defp validate_labels(%{label_id: id, label_ids: ids}) when not is_nil(id) and not is_nil(ids),
    do: Input.invalid(:label_ids, "cannot be combined with label_id")

  defp validate_labels(_filters), do: :ok

  defp view(conn, type, filters) do
    caller = ActorToken.draft_book_caller(conn)

    with {:ok, _} <- Authority.read(caller) do
      result = project(caller, type, filters)
      with {:ok, _} <- Authority.read(caller), do: result
    end
  end

  defp project(
         _,
         type,
         %{sort: "revision_desc", projection: nil, cursor: nil, archived: nil} = filters
       ) do
    LibraryProjection.updated_page(type, filters)
  end

  defp project(_, _, %{sort: sort, offset: offset}) when not is_nil(sort) or not is_nil(offset),
    do:
      Input.invalid(:sort, "offset requires revision_desc without projection, cursor or archived")

  defp project(caller, type, %{projection: "management", confirmed: nil} = filters) do
    binding = {caller, type, Map.delete(filters, :cursor)}

    with {:ok, id} <- management_after(binding, filters.cursor),
         {:ok, view, next} <- LibraryProjection.management(type, filters, id, filters.limit) do
      {:ok, Map.put(view, :next_cursor, management_next(binding, next))}
    end
  end

  defp project(_, type, %{projection: nil, cursor: nil} = filters),
    do: LibraryProjection.effective(type, filters)

  defp project(_, _, _),
    do: Input.invalid(:projection, "incompatible knowledge projection filters")

  defp management_after(_, nil), do: {:ok, nil}

  defp management_after(binding, token) do
    case Phoenix.Token.decrypt(Endpoint, @management_salt, token, max_age: 300) do
      {:ok, {^binding, id}} -> {:ok, id}
      _ -> {:error, :bad_request}
    end
  end

  defp management_next(_, nil), do: nil

  defp management_next(binding, id),
    do: Phoenix.Token.encrypt(Endpoint, @management_salt, {binding, id})

  defp optional(type), do: {:default, {:nullable, type}, nil}
  defp parse_query_value(key, "true") when key in [:confirmed, :archived], do: true
  defp parse_query_value(key, "false") when key in [:confirmed, :archived], do: false

  defp parse_query_value(:label_ids, value)
       when is_binary(value) and byte_size(value) <= @max_label_ids_bytes,
       do: String.split(value, ",")

  defp parse_query_value(:label_ids, _value), do: :invalid

  defp parse_query_value(key, value)
       when key in [:limit, :offset] and is_binary(value) and byte_size(value) <= 10 do
    case Integer.parse(value) do
      {limit, ""} -> limit
      _ -> :invalid
    end
  end

  defp parse_query_value(_key, value), do: value
end
