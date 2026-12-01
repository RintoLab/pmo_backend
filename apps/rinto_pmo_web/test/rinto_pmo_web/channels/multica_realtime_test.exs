defmodule RintoPMOWeb.MulticaRealtimeTest do
  use ExUnit.Case, async: false

  alias RintoPMO.MulticaChat.{Client, Realtime}
  alias RintoPMOWeb.MulticaWSFixture

  @session "018cccc4-7abf-7000-8000-000000000021"
  @token "mul_local_websocket_fixture"
  @alt_name {:Extension, {2, 5, 29, 17}, false, [{:dNSName, ~c"localhost"}]}
  @signing [digest: :sha256, key: {:namedCurve, {1, 2, 840, 10_045, 3, 1, 7}}]

  test "authenticates through WSS, publishes matching events and reconnects after a close" do
    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: @signing, peer: @signing ++ [extensions: [@alt_name]]},
        client_chain: %{root: @signing, peer: @signing}
      })

    peer =
      start_supervised!(
        {Bandit,
         [
           plug: {MulticaWSFixture, self()},
           scheme: :https,
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false,
           thousand_island_options: [transport_options: Keyword.take(server, [:cert, :key])]
         ]}
      )

    assert {:ok, {_, port}} = ThousandIsland.listener_info(peer)

    assert {:ok, conn} =
             Mint.HTTP.connect(:https, "localhost", port,
               protocols: [:http1],
               transport_opts: [cacerts: client[:cacerts]]
             )

    assert {:ok, _} = Mint.HTTP.close(conn)

    put_credentials(port)
    :ok = Realtime.subscribe(@session)
    start_supervised!({Realtime, [name: __MODULE__, cacerts: client[:cacerts]]})

    assert_receive {:upgrade, %{"workspace_id" => @session}, []}, 4_000

    assert_receive {:auth, peer_pid, %{"type" => "auth", "payload" => %{"token" => @token}}},
                   2_000

    assert_receive {:multica_chat_connection, :ready}

    send(
      peer_pid,
      {:emit, %{"type" => "chat:session_deleted", "payload" => %{"chat_session_id" => @session}}}
    )

    assert_receive {:multica_chat, :deleted, %{}}
    send(peer_pid, :close)
    assert_receive {:multica_chat_connection, :disconnected}

    assert_receive {:upgrade, %{"workspace_id" => @session}, []}, 4_000

    assert_receive {:auth, new_peer, %{"type" => "auth", "payload" => %{"token" => @token}}},
                   2_000

    refute peer_pid == new_peer
    assert_receive {:multica_chat_connection, :ready}
  end

  defp put_credentials(port) do
    prior = Application.get_env(:rinto_pmo, Client)

    Application.put_env(:rinto_pmo, Client,
      origin: "https://localhost:#{port}",
      workspace_id: @session,
      token: @token
    )

    on_exit(fn ->
      if prior,
        do: Application.put_env(:rinto_pmo, Client, prior),
        else: Application.delete_env(:rinto_pmo, Client)
    end)
  end
end
