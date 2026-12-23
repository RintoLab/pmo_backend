defmodule RintoPMOWeb.V1.KnowledgeController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.Input
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.Plugs.ActorToken

  def action(conn, _opts) do
    audit = %{actor_id: ActorToken.current_actor!(conn).id, channel: "http_api"}
    caller = ActorToken.draft_book_caller(conn)

    with {:ok, params} <- params(conn),
         {:ok, result} <- KnowledgeAPI.call(action_name(conn), params, audit, :http, caller) do
      conn |> put_resp_header("cache-control", "no-store") |> json(result)
    end
  end

  defp params(conn) do
    if Enum.any?(Map.keys(conn.path_params), &Map.has_key?(conn.body_params, &1)) do
      Input.invalid(:fields, "must not repeat path parameters")
    else
      {:ok, Map.merge(conn.body_params, conn.path_params)}
    end
  end
end
