defmodule RintoPMOWeb.V1.MCPTokenController do
  @moduledoc false
  use RintoPMOWeb, :controller

  require Logger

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
    actors =
      Enum.map(MCPCredentials.eligible_actors(), fn actor ->
        Map.put(public_actor(actor), :kind, actor.kind)
      end)

    json(conn, Map.put(Capabilities.catalog(), :actors, actors))
  end

  def index(conn, _params) do
    json(conn, %{tokens: Enum.map(MCPCredentials.list(), &public_token/1)})
  end

  def create(%{body_params: body} = conn, _params) do
    with {:ok, actor_id, requested_keys} <- issue_params(conn, body),
         {:ok, keys} <- grant_keys(conn, requested_keys, :issue),
         {:ok, credential, token} <-
           MCPCredentials.issue(conn.assigns.current_actor, actor_id, keys) do
      conn
      |> put_status(:created)
      |> json(%{credential: public_token(credential), token: token})
    else
      {:error, code} -> error(conn, code)
    end
  end

  def update(%{body_params: body} = conn, _params) do
    with {:ok, requested_keys} <- update_params(conn, body),
         {:ok, keys} <- grant_keys(conn, requested_keys, :replace),
         {:ok, credential} <-
           MCPCredentials.replace_capabilities(
             conn.assigns.current_actor,
             conn.path_params["id"],
             keys
           ) do
      json(conn, %{credential: public_token(credential)})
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
    if json_request?(conn), do: {:ok, actor_id, keys}, else: {:error, :invalid_mcp_token_request}
  end

  defp issue_params(_conn, _body), do: {:error, :invalid_mcp_token_request}

  defp update_params(conn, %{"capability_keys" => keys} = body) when map_size(body) == 1 do
    if json_request?(conn), do: {:ok, keys}, else: {:error, :invalid_mcp_token_update_request}
  end

  defp update_params(_conn, _body), do: {:error, :invalid_mcp_token_update_request}

  defp json_request?(conn) do
    case get_req_header(conn, "content-type") do
      [type] -> match?({:ok, "application", "json", _params}, ConnUtils.media_type(type))
      _invalid -> false
    end
  end

  defp grant_keys(conn, requested_keys, surface) do
    {keys, replaced} = Capabilities.canonicalize(requested_keys)

    with :ok <- Capabilities.validate(keys) do
      if replaced != [] do
        Logger.info("legacy_mcp_grant_key",
          surface: surface,
          keys: Enum.join(Enum.sort(replaced), ","),
          issuer_actor_id: conn.assigns.current_actor.id
        )
      end

      {:ok, keys}
    end
  end

  defp public_token(credential) do
    %{
      id: credential.id,
      actor: public_actor(credential.actor),
      capability_keys: Capabilities.canonical_keys(credential.capability_keys),
      issued_at: credential.inserted_at,
      revoked_at: credential.revoked_at,
      status: MCPCredentials.status(credential)
    }
  end

  defp public_actor(actor), do: %{id: actor.id, name: actor.name}

  defp error(conn, code) do
    status = ErrorJSON.status!(code)
    conn |> put_status(status) |> json(ErrorJSON.render("#{status}.json", %{code: code}))
  end
end
