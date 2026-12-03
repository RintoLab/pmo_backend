defmodule RintoPMOWeb.V1.MCPTokenController do
  @moduledoc false
  use RintoPMOWeb, :controller

  alias Plug.Conn.Utils, as: ConnUtils
  alias RintoPMO.MCPCredentials
  alias RintoPMOWeb.{ErrorJSON, MCP.Capabilities}

  def action(conn, _options) do
    apply(__MODULE__, action_name(conn), [conn, conn.params])
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      error(conn, :mcp_token_store_unavailable)
  end

  def catalog(conn, _params) do
    json(
      conn,
      Map.put(
        Capabilities.catalog(),
        :agents,
        Enum.map(MCPCredentials.eligible_agents(), &agent/1)
      )
    )
  end

  def index(conn, _params) do
    json(conn, %{tokens: Enum.map(MCPCredentials.list(), &public_token/1)})
  end

  def create(%{body_params: body} = conn, _params) do
    with {:ok, actor_id, keys} <- issue_params(conn, body),
         :ok <- Capabilities.validate(keys),
         {:ok, credential, token} <-
           MCPCredentials.issue(conn.assigns.current_actor, actor_id, keys) do
      conn
      |> put_status(:created)
      |> json(%{credential: public_token(credential), token: token})
    else
      {:error, code} -> error(conn, code)
    end
  end

  def delete(conn, _params) do
    case MCPCredentials.revoke(conn.assigns.current_actor, conn.path_params["id"]) do
      :ok -> send_resp(conn, :no_content, "")
      {:error, code} -> error(conn, code)
    end
  end

  defp issue_params(conn, %{"actor_id" => actor_id, "capability_keys" => keys} = body)
       when map_size(body) == 2 do
    with [type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _params} <- ConnUtils.media_type(type) do
      {:ok, actor_id, keys}
    else
      _invalid -> {:error, :invalid_mcp_token_request}
    end
  end

  defp issue_params(_conn, _body), do: {:error, :invalid_mcp_token_request}

  defp public_token(credential) do
    %{
      id: credential.id,
      actor: agent(credential.actor),
      capability_keys: credential.capability_keys,
      issued_at: credential.inserted_at,
      revoked_at: credential.revoked_at,
      status: status(credential)
    }
  end

  defp agent(actor), do: %{id: actor.id, name: actor.name}

  defp status(%{revoked_at: %DateTime{}}), do: "revoked"

  defp status(%{actor: %{source: :multica, enabled: true, archived_at: nil}}), do: "active"

  defp status(_inactive), do: "actor_unavailable"

  defp error(conn, code) do
    status = ErrorJSON.status!(code)
    conn |> put_status(status) |> json(ErrorJSON.render("#{status}.json", %{code: code}))
  end
end
