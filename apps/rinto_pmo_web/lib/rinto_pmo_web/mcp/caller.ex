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
  alias RintoPMOWeb.MCP.Reply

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

  @doc """
  The topic a call names, and a refusal when it names two.

  A topic reaches a tool two ways: the connection's header, which is how a
  process that lives inside a topic speaks as itself, and the `topic_id`
  argument, which is how a session started outside one says which topic it
  found. The header wins, and an argument that disagrees is refused rather than
  ignored -- a topic's own process must not be able to write into another one
  because the model passed a different id.

  `{:ok, nil}` is a call outside any topic. Whether that is allowed is the
  tool's question; a proposal needs one, a note does not.
  """
  @spec topic(FastestMCP.Context.t(), map()) :: {:ok, String.t() | nil} | term()
  def topic(ctx, args) do
    header = conversation_id(ctx)
    named = presence(Map.get(args, "topic_id"))

    cond do
      is_nil(header) ->
        {:ok, named}

      is_nil(named) ->
        {:ok, header}

      String.downcase(header) == String.downcase(named) ->
        {:ok, header}

      true ->
        Reply.input_error(
          "this connection is inside topic #{header}, but topic_id names #{named}; " <>
            "a topic's process can only write to its own topic"
        )
    end
  end

  # An unset variable in a client's header template expands to nothing, which
  # is the client saying it is not in a topic.
  defp presence(""), do: nil
  defp presence(value) when is_binary(value), do: value
  defp presence(_absent), do: nil
end
