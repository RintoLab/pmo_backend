defmodule RintoPMOWeb.MCP.Caller do
  @moduledoc """
  Who an MCP request is from: the actor its token names, and the topic it is
  running inside, if any.

  The token is the one `/api/v1` takes, checked the same way
  (`RintoPMO.Actors.authenticate/1`), so a client configured for the CLI is
  configured for this. It is not a plug in a pipeline because a plug that halts
  hides the `WWW-Authenticate` challenge MCP clients expect; FastestMCP answers
  the 401 itself when this refuses.

  The topic comes from the `X-Rinto-Conversation-Id` header, which is to an MCP
  client what `RINTO_CONVERSATION_ID` is to the CLI. The backend starts each
  topic's agent with that variable in its environment, and the agent's MCP
  configuration sends it -- `"X-Rinto-Conversation-Id":
  "${RINTO_CONVERSATION_ID}"` in Pi's `mcp.json` -- so each topic speaks as
  itself through one shared configuration. It is trusted exactly as far as the
  CLI's `conversation_id` body field is: both are the caller's word, behind the
  same token.
  """

  alias RintoPMO.Actors

  @conversation_header "x-rinto-conversation-id"

  @type t :: %{actor: Actors.Actor.t(), conversation_id: String.t() | nil}

  @doc false
  def authenticate(input, _ctx) do
    with "Bearer " <> token <- Map.get(input, "authorization") || "",
         {:ok, actor} <- Actors.authenticate(String.trim(token)) do
      {:ok,
       %{
         principal: %{"sub" => actor.id},
         auth: %{actor: actor, conversation_id: conversation_id(input)}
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

  @doc "The topic the request is running inside, or `nil` outside one."
  @spec conversation_id(FastestMCP.Context.t() | map()) :: String.t() | nil
  def conversation_id(%{auth: %{conversation_id: conversation_id}}), do: conversation_id

  def conversation_id(%{"headers" => headers}) when is_map(headers) do
    case Map.get(headers, @conversation_header) do
      value when is_binary(value) -> presence(String.trim(value))
      _absent -> nil
    end
  end

  def conversation_id(_input), do: nil

  # An unset variable in a client's header template expands to nothing, which
  # is the client saying it is not in a topic.
  defp presence(""), do: nil
  defp presence(value), do: value
end
