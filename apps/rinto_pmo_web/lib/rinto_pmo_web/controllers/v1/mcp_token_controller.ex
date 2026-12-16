defmodule RintoPMOWeb.V1.MCPTokenController do
  @moduledoc false
  use RintoPMOWeb, :controller

  require Logger

  alias Plug.Conn.Utils, as: ConnUtils
  alias RintoPMO.MCPCredentials
  alias RintoPMO.MCPCredentials.Grants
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

    entries = Capabilities.catalog()
    catalog = grants(entries)
    json(conn, entries |> Map.merge(catalog.metadata) |> Map.put(:actors, actors))
  end

  def index(conn, _params) do
    catalog = grants(Capabilities.catalog())

    json(conn, %{
      tokens: Enum.map(MCPCredentials.list(), &public_token(&1, catalog)),
      complete: true,
      catalog_version: catalog.metadata.catalog_version
    })
  end

  def create(%{body_params: body} = conn, _params) do
    catalog = grants(Capabilities.catalog())

    with {:ok, request} <- params(conn, body, :issue),
         {:ok, credential, token} <-
           MCPCredentials.issue(conn.assigns.current_actor, request, catalog) do
      conn
      |> put_status(:created)
      |> json(%{credential: public_token(credential, catalog), token: token})
    else
      {:error, code} -> error(conn, code)
    end
  end

  def update(%{body_params: body} = conn, _params) do
    catalog = grants(Capabilities.catalog())

    with {:ok, request} <- params(conn, body, :replace),
         {:ok, credential} <-
           MCPCredentials.replace_capabilities(
             conn.assigns.current_actor,
             conn.path_params["id"],
             request,
             catalog
           ) do
      json(conn, %{credential: public_token(credential, catalog)})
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

  defp grants(entries), do: entries |> Map.values() |> List.flatten() |> Grants.catalog()

  defp params(conn, body, action) do
    case json_request?(conn) && decode(conn, body, action) do
      %{} = request -> {:ok, request}
      _ when action == :issue -> {:error, :invalid_mcp_token_request}
      _ -> {:error, :invalid_mcp_token_update_request}
    end
  end

  defp decode(conn, %{"actor_id" => id, "capability_keys" => keys} = body, :issue)
       when map_size(body) == 2 do
    %{
      intent: "issue",
      actor_id: id,
      legacy: true,
      capability_keys: legacy_keys(conn, keys, :issue)
    }
  end

  defp decode(
         _conn,
         %{"actor_id" => id, "capability_keys" => keys, "catalog_version" => version} = body,
         :issue
       )
       when map_size(body) == 3 and is_binary(version) and version != "" do
    %{
      intent: "issue",
      actor_id: id,
      legacy: false,
      capability_keys: keys,
      catalog_version: version
    }
  end

  defp decode(conn, %{"capability_keys" => keys} = body, :replace) when map_size(body) == 1 do
    %{intent: "replace", legacy: true, capability_keys: legacy_keys(conn, keys, :replace)}
  end

  defp decode(
         _conn,
         %{
           "actor_id" => id,
           "intent" => intent,
           "capability_keys" => keys,
           "catalog_version" => <<_, _::binary>> = version,
           "baseline" => <<_, _::binary>> = baseline,
           "grant_revision" => revision
         } = body,
         :replace
       )
       when map_size(body) == 6 and intent in ["replace", "complete"] and is_binary(revision) and
              is_binary(id) do
    if Regex.match?(~r/\A[1-9][0-9]*\z/, revision) and Ecto.UUID.cast(id) == {:ok, id} do
      %{
        intent: intent,
        actor_id: id,
        legacy: false,
        capability_keys: keys,
        catalog_version: version,
        grant_revision: revision,
        baseline: baseline
      }
    end
  end

  defp decode(_, _, _), do: nil

  defp json_request?(conn) do
    case get_req_header(conn, "content-type") do
      [type] -> match?({:ok, "application", "json", _params}, ConnUtils.media_type(type))
      _invalid -> false
    end
  end

  defp legacy_keys(conn, requested_keys, surface) do
    {keys, replaced} = Capabilities.canonicalize(requested_keys)

    if replaced != [] and Capabilities.validate(keys) == :ok do
      Logger.info("legacy_mcp_grant_key",
        surface: surface,
        keys: Enum.join(Enum.sort(replaced), ","),
        issuer_actor_id: conn.assigns.current_actor.id
      )
    end

    keys
  end

  defp public_token(credential, catalog) do
    Map.merge(Grants.project(credential, catalog), %{
      id: credential.id,
      actor: public_actor(credential.actor),
      issued_at: credential.inserted_at,
      revoked_at: credential.revoked_at,
      status: MCPCredentials.status(credential)
    })
  end

  defp public_actor(actor), do: %{id: actor.id, name: actor.name}

  defp error(conn, code) do
    status = ErrorJSON.status!(code)
    conn |> put_status(status) |> json(ErrorJSON.render("#{status}.json", %{code: code}))
  end
end
