defmodule RintoPMOWeb.MCPHelpers do
  @moduledoc """
  Calling an MCP tool the way a client does, for tests.

  The token is the installation's one, as in the CLI's configuration, and the
  topic header is what a process inside a topic sends. A refusal is a result
  the model reads, so `refusal!/1` returns its text rather than raising.
  """

  alias FastestMCP.Tools.Result

  @doc "The input a client sends: the token, and optionally the topic header."
  def caller(conversation_id \\ nil) do
    headers =
      if conversation_id, do: %{"x-rinto-conversation-id" => conversation_id}, else: %{}

    %{
      "authorization" => "Bearer #{RintoPMO.Actors.configured_token()}",
      "headers" => headers
    }
  end

  @doc "Calls a tool on one server in process."
  def call(server, tool, args, auth_input \\ caller()) do
    FastestMCP.call_tool(server, tool, args, auth_input: auth_input)
  end

  @doc "The text of an error result."
  def refusal!({:ok, %Result{is_error: true, content: content}}), do: text(content)

  defp text([%{type: "text", text: text}]), do: text
  defp text([%{"type" => "text", "text" => text}]), do: text
  defp text(text) when is_binary(text), do: text
end
