defmodule RintoPMOWeb.V1.KnowledgeController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.Input
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.Plugs.KnowledgeApprovalCaller

  # These three routes share the domain commands with MCP. All other Web
  # access to knowledge uses the read-only library projection.
  def action(conn, _opts) do
    operation = action_name(conn)

    with {:ok, params} <- params(conn),
         {:ok, audit} <- KnowledgeApprovalCaller.audit(conn, operation, params),
         {:ok, result} <- KnowledgeAPI.call(operation, params, audit, :http) do
      conn |> put_resp_header("cache-control", "no-store") |> json(result)
    end
  end

  defp params(conn) do
    if Map.has_key?(conn.body_params, "id") do
      Input.invalid(:fields, "must not repeat path parameters")
    else
      {:ok, Map.merge(conn.body_params, conn.path_params)}
    end
  end
end
