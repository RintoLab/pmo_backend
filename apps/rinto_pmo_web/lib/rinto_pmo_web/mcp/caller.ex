defmodule RintoPMOWeb.MCP.Caller do
  @moduledoc "Turns the current request's grant record into the MCP actor and credential principal."

  alias RintoPMO.{Actors, MCPCredentials}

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
       auth: %{actor: grant.actor, credential_id: grant.credential_id},
       capabilities: grant.capability_keys
     }}
  end

  defp result({:error, :unauthorized}), do: {:error, :unauthorized}

  defp result({:error, :unavailable}),
    do: {:error, {:internal_error, "MCP authentication is temporarily unavailable"}}

  @doc "The actor the request's token names."
  @spec actor(FastestMCP.Context.t()) :: Actors.Actor.t()
  def actor(%{auth: %{actor: actor}}), do: actor
end
