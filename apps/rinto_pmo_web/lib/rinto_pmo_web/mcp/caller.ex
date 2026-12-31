defmodule RintoPMOWeb.MCP.Caller do
  @moduledoc "Turns the current request's grant record into the MCP actor and credential principal."

  alias RintoPMO.{Actors, MCPCredentials}
  alias RintoPMOWeb.MCP.Capabilities

  @doc false
  def authenticate(input, _context) do
    case input do
      %{"assigns" => %{"mcp_authorization" => authorization}} -> result(authorization)
      %{"authorization" => header} -> header |> lookup() |> result()
      _no_credentials -> {:error, :unauthorized}
    end
  end

  @doc false
  def lookup(header) do
    header
    |> bearer()
    |> MCPCredentials.authenticate()
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp bearer(<<scheme::binary-size(6), " ", token::binary>>) do
    if String.downcase(scheme, :ascii) == "bearer", do: token
  end

  defp bearer(_header), do: nil

  defp result({:ok, grant}) do
    {:ok,
     %{
       principal: %{"sub" => grant.credential_id},
       # FastestMCP fingerprints auth for legacy sessions, so keep only stable IDs here.
       auth: %{credential_id: grant.credential_id, actor_id: grant.actor.id},
       capabilities: grant.capability_keys
     }}
  end

  defp result({:error, :unauthorized}), do: {:error, :unauthorized}

  defp result({:error, :unavailable}),
    do: {:error, {:internal_error, "MCP authentication is temporarily unavailable"}}

  @doc false
  def draft_book_caller(%{auth: auth, server: server}) do
    published = MapSet.new(Capabilities.catalog(server).tools, & &1.key)
    {:mcp, auth.actor_id, auth.credential_id, published}
  end

  @doc false
  def requirement_caller(%{auth: auth, server: server}) do
    catalog = Capabilities.catalog(server)
    published = MapSet.new(catalog.tools ++ catalog.resource_templates, & &1.key)
    {:mcp, auth.actor_id, auth.credential_id, published}
  end

  @doc false
  def document_caller(%{auth: auth, server: server}) do
    catalog = Capabilities.catalog(server)

    published =
      MapSet.new(catalog.tools ++ catalog.resource_templates ++ catalog.permissions, & &1.key)

    {:mcp, auth.actor_id, auth.credential_id, published}
  end

  @doc "Loads the current actor named by the authenticated request."
  @spec actor(FastestMCP.Context.t()) :: Actors.Actor.t()
  def actor(%{auth: %{actor_id: actor_id}}), do: Actors.get_actor!(actor_id)
end
