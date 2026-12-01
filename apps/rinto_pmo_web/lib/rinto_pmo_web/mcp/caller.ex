defmodule RintoPMOWeb.MCP.Caller do
  @moduledoc """
  The authenticated PMO actor for an MCP request.

  The token is the one `/api/v1` takes, checked the same way
  (`RintoPMO.Actors.authenticate/1`), so a client configured for the CLI is
  configured for this. It is not a plug in a pipeline because a plug that halts
  hides the `WWW-Authenticate` challenge MCP clients expect; FastestMCP answers
  the 401 itself when this refuses.

  """

  alias RintoPMO.Actors
  @type t :: %{actor: Actors.Actor.t()}

  @doc false
  def authenticate(input, _ctx) do
    with "Bearer " <> token <- Map.get(input, "authorization") || "",
         {:ok, actor} <- Actors.authenticate(String.trim(token)) do
      {:ok,
       %{
         principal: %{"sub" => actor.id},
         auth: %{actor: actor}
       }}
    else
      {:error, code} when code in [:token_not_configured, :human_actor_missing] ->
        {:error, {:unauthorized, RintoPMOWeb.ErrorJSON.render("401.json", %{code: code}).message}}

      _missing_or_wrong ->
        {:error, :unauthorized}
    end
  end

  @doc "The actor the request's token names."
  @spec actor(FastestMCP.Context.t()) :: Actors.Actor.t()
  def actor(%{auth: %{actor: actor}}), do: actor
end
