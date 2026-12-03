defmodule RintoPMO.MulticaChat.AgentSyncTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.Actors
  alias RintoPMO.Actors.Actor
  alias RintoPMO.MulticaChat.{AgentSync, Client}

  @id "726cf426-ad50-4484-a185-6eb35999b5bb"
  @other "38437924-b26f-4cad-8be6-3ff805a2035e"
  @workspace "8620e28f-3663-412a-92cb-d5abfc111ea3"

  setup {Req.Test, :verify_on_exit!}
  setup {Req.Test, :set_req_test_from_context}

  setup do
    original = Application.get_env(:rinto_pmo, Client, [])

    Application.put_env(:rinto_pmo, Client,
      origin: "https://multica.example.test",
      token: "mul_test",
      workspace_id: @workspace,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn -> Application.put_env(:rinto_pmo, Client, original) end)
    :ok
  end

  test "repeated sync updates the same upstream ID and archives disappeared agents without deletion" do
    owner = insert(:human_profile, avatar_url: "https://example.test/me.png")
    initial = agent(@id)
    responds([initial, agent(@other)])
    assert :ok = AgentSync.refresh()

    assert %Actor{kind: :agent, source: :multica, enabled: true} = first = Actors.get_actor!(@id)
    assert first.name == initial["name"]
    assert first.description == initial["description"]
    assert first.avatar_url == initial["avatar_url"]

    updated = %{initial | "name" => "Renamed", "avatar_url" => nil, "description" => "New bio"}
    responds([updated])
    assert :ok = AgentSync.refresh()
    responds([updated])
    assert :ok = AgentSync.refresh()

    assert [gone, current] = Actors.list_multica_agents()
    assert gone.id == @other and not gone.enabled and match?(%DateTime{}, gone.archived_at)
    assert current.id == @id and current.name == "Renamed" and current.enabled
    assert current.description == "New bio" and is_nil(current.avatar_url)
    assert current.inserted_at == first.inserted_at
    assert Actors.get_owner() == owner

    archived_at = "2026-12-03T00:00:00.123456789Z"
    responds([Map.put(initial, "archived_at", archived_at), agent(@other)])
    assert :ok = AgentSync.refresh()

    assert %Actor{archived_at: ~U[2026-12-03 00:00:00.123456Z], enabled: false} =
             Actors.get_actor!(@id)

    assert %Actor{archived_at: nil, enabled: true} = Actors.get_actor!(@other)
  end

  test "an upstream failure, malformed snapshot or colliding ID leaves the last snapshot intact" do
    owner = insert(:human_profile)
    legacy = insert(:actor, kind: :ai, default: true)
    current = insert(:multica_agent, id: @id)

    Req.Test.expect(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 503, "unavailable") end)
    assert {:error, :unavailable} = AgentSync.refresh()
    responds([agent(@other), Map.put(agent(@id), "archived_at", "not-a-date")])
    assert {:error, :unexpected_response} = AgentSync.refresh()
    responds([agent(@id), agent(@id)])
    assert {:error, :unexpected_response} = AgentSync.refresh()

    for other_id <- [owner.id, legacy.id] do
      responds([agent(@other), agent(other_id)])
      assert {:error, :actor_id_collision} = AgentSync.refresh()
    end

    assert [^current] = Actors.list_multica_agents()
    assert Repo.get!(Actor, owner.id) == owner
    assert Repo.get!(Actor, legacy.id) == legacy
  end

  test "a supervised worker refreshes on start and retries on its timer after failure" do
    caller = self()

    Req.Test.expect(__MODULE__, fn conn ->
      send(caller, :startup_sync)
      Plug.Conn.send_resp(conn, 503, "unavailable")
    end)

    Req.Test.stub(__MODULE__, fn conn ->
      send(caller, :scheduled_sync)
      Req.Test.json(conn, [agent(@id)])
    end)

    worker = start_supervised!({AgentSync, interval: 20})
    assert_receive :startup_sync, 1_000
    assert_receive :scheduled_sync, 1_000
    _ = :sys.get_state(worker)
    assert %Actor{source: :multica} = Actors.get_actor!(@id)
  end

  defp responds(agents) do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/agents"
      assert Plug.Conn.fetch_query_params(conn).query_params == %{"include_archived" => "true"}
      assert Plug.Conn.get_req_header(conn, "x-workspace-id") == [@workspace]
      Req.Test.json(conn, agents)
    end)
  end

  defp agent(id) do
    %{
      "id" => id,
      "name" => "Agent",
      "description" => "Upstream bio",
      "avatar_url" => "https://multica.example.test/agent.png"
    }
  end
end
