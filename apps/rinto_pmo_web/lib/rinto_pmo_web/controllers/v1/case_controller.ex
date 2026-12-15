defmodule RintoPMOWeb.V1.CaseController do
  use RintoPMOWeb, :controller

  alias RintoPMOWeb.CaseAPI
  alias RintoPMOWeb.Plugs.ActorToken

  def action(conn, _) do
    with {:ok, params} <- params(conn),
         {:ok, data} <-
           CaseAPI.call(
             action_name(conn),
             params,
             ActorToken.current_actor!(conn).id,
             "http_api",
             ~w(document draft_book)
           ) do
      json(conn, data)
    end
  end

  defp params(%{method: "POST", query_params: query, body_params: body} = conn)
       when map_size(query) == 0 do
    if match?(["application/json" <> _], get_req_header(conn, "content-type")),
      do: combine(conn, body),
      else: invalid()
  end

  defp params(%{method: verb, query_params: query} = conn) when verb in ["GET", "HEAD"] do
    with {:ok, fields} <- combine(conn, query) do
      {:ok, Map.new(fields, fn {k, v} -> {k, decode(k, v)} end)}
    end
  end

  defp params(_), do: invalid()

  defp combine(conn, params) do
    path = conn.path_params

    if Enum.any?(Map.keys(path), &Map.has_key?(params, &1)) or
         (action_name(conn) == :show and Map.has_key?(params, "revision_id")) do
      invalid()
    else
      {:ok, Map.merge(path, params)}
    end
  end

  defp invalid, do: {:error, :validation_error, %{"fields" => ["invalid"]}}

  defp decode("label_ids", v) when is_binary(v), do: String.split(v, ",")
  defp decode("label_ids", _), do: nil

  defp decode("limit", v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp decode("all_versions", "true"), do: true
  defp decode("all_versions", "false"), do: false
  defp decode(_, v), do: v
end
