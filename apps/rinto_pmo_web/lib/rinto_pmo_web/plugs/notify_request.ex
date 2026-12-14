defmodule RintoPMOWeb.Plugs.NotifyRequest do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @body_limit 16_384

  @impl true
  def init(_options) do
    Plug.Parsers.init(
      parsers: [:json],
      pass: ["*/*"],
      # Bandit can return :more at an exact chunk boundary before reading
      # the terminating chunk. Allow one byte of lookahead, not extra payload.
      length: @body_limit + 1,
      body_reader: {__MODULE__, :read_notification, []},
      json_decoder: Phoenix.json_library()
    )
  end

  @impl true
  def call(%Plug.Conn{path_info: ["webhook"]} = conn, options) do
    Plug.Parsers.call(conn, options)
  rescue
    _error in Plug.Parsers.ParseError ->
      reply(conn, 400, :invalid_json, "The JSON request is malformed.")
  end

  def call(conn, _options), do: conn

  # Plug.Parsers raises on :more and discards the updated connection. Reply
  # here so Bandit drains only unread bytes before the next keep-alive request.
  @doc false
  def read_notification(conn, opts) do
    case read_body(conn, opts) do
      {status, body, conn} when status == :more or byte_size(body) > @body_limit ->
        halted = reply(conn, 422, :invalid_fields, "The notification payload is too large.")
        {:ok, "", halted}

      result ->
        result
    end
  end

  defp reply(conn, status, code, message) do
    conn
    |> RintoPMOWeb.NotifyResponse.error(status, code, message)
    |> halt()
  end
end
