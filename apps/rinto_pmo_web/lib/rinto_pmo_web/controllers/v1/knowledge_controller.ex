defmodule RintoPMOWeb.V1.KnowledgeController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.Input
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.Plugs.KnowledgeApprovalCaller

  # Existing bot proofs authorize only their recorded confirmation; the
  # version read and new review actions use the bearer path.
  def action(conn, _opts) do
    operation = action_name(conn)

    with {:ok, params} <- params(conn),
         {:ok, audit} <- KnowledgeApprovalCaller.audit(conn, operation, params),
         {:ok, result} <- KnowledgeAPI.call(operation, params, audit, :http) do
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
