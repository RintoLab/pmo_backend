defmodule RintoPMOWeb.V1.KnowledgeController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.Input
  alias RintoPMOWeb.{ConfirmationSession, KnowledgeAPI}
  alias RintoPMOWeb.Plugs.ActorToken

  @human_actions [:habit_confirm, :fact_confirm, :fact_archive]
  @no_store_actions [:confirmation_configuration, :confirmation_session | @human_actions]
  @create_actions [:habit_register, :fact_register, :fact_propose_correction, :skill_record]

  # Phoenix assigns the routed action. Each action is dispatched through the
  # same domain contract as MCP, after applying the HTTP authentication rules.
  def action(conn, _opts) do
    operation = action_name(conn)

    conn =
      if operation in @no_store_actions do
        put_resp_header(conn, "cache-control", "no-store")
      else
        conn
      end

    dispatch(operation, conn)
  end

  defp dispatch(:confirmation_configuration, conn) do
    json(conn, %{configured: ConfirmationSession.configured?()})
  end

  defp dispatch(:confirmation_session, conn) do
    with {:ok, %{"confirmation_token" => token}} <-
           Input.parse(conn.body_params, [{"confirmation_token", {:nonblank, 128}}]),
         {:ok, conn, result} <- ConfirmationSession.create(conn, token) do
      json(conn, result)
    end
  end

  defp dispatch(operation, conn) do
    with {:ok, audit} <- audit(operation, conn),
         {:ok, params} <- params(conn),
         {:ok, result} <- KnowledgeAPI.call(operation, params, audit, :http) do
      conn
      |> put_status(if(operation in @create_actions, do: :created, else: :ok))
      |> json(result)
    end
  end

  defp audit(operation, conn) when operation in @human_actions,
    do: ConfirmationSession.authorize(conn)

  defp audit(_operation, conn) do
    {:ok, %{actor_id: ActorToken.current_actor!(conn).id, channel: "http_api"}}
  end

  defp params(%{method: "GET"} = conn),
    do: merge_path(conn, Map.new(conn.query_params, &query_value/1))

  defp params(conn), do: merge_path(conn, conn.body_params)

  defp merge_path(conn, params) do
    if Enum.any?(Map.keys(conn.path_params), &Map.has_key?(params, &1)) do
      Input.invalid(:fields, "must not repeat path parameters")
    else
      {:ok, Map.merge(params, conn.path_params)}
    end
  end

  defp query_value({key, "true"}) when key in ["archived", "confirmed"], do: {key, true}
  defp query_value({key, "false"}) when key in ["archived", "confirmed"], do: {key, false}

  defp query_value({"limit", value}) when is_binary(value) and byte_size(value) <= 2 do
    case Integer.parse(value) do
      {limit, ""} -> {"limit", limit}
      _ -> {"limit", value}
    end
  end

  defp query_value(value), do: value
end
