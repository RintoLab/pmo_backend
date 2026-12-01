defmodule RintoPMOWeb.MulticaWSFixture do
  @moduledoc false
  @behaviour WebSock

  @impl WebSock
  def init({:socket, test_pid}), do: {:ok, test_pid}
  def init(test_pid) when is_pid(test_pid), do: test_pid

  def call(%Plug.Conn{path_info: ["ws"]} = conn, test_pid) do
    conn = Plug.Conn.fetch_query_params(conn)
    send(test_pid, {:upgrade, conn.query_params, Plug.Conn.get_req_header(conn, "authorization")})
    WebSockAdapter.upgrade(conn, __MODULE__, {:socket, test_pid}, timeout: 10_000)
  end

  @impl WebSock
  def handle_in({json, opcode: :text}, test_pid) do
    send(test_pid, {:auth, self(), JSON.decode!(json)})
    {:push, {:text, ~s({"type":"auth_ack"})}, test_pid}
  end

  @impl WebSock
  def handle_info({:emit, frame}, test_pid), do: {:push, {:text, JSON.encode!(frame)}, test_pid}
  def handle_info(:close, test_pid), do: {:stop, :normal, test_pid}
end
