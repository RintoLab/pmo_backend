defmodule RintoPMOWeb.MCP.ActorToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.ActorsMock
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Toolsets
  alias RintoPMOWeb.V1.ActorJSON

  describe "actor_list" do
    test "returns the actual actors through the shared safe JSON view", %{
      human_actor: actor,
      current_actor: agent
    } do
      expect(ActorsMock, :list_actors, fn -> RintoPMO.Actors.list_actors() end)

      assert {:ok, %{actors: rows}} = call(Toolsets.server(:dev), "actor_list", %{})
      assert Enum.sort(Enum.map(rows, & &1["id"])) == Enum.sort([actor.id, agent.id])
      row = Enum.find(rows, &(&1["id"] == actor.id))

      assert row == Reply.as_json(ActorJSON.data(actor))
      assert row["id"] == actor.id
      assert row["kind"] == "human"
      assert row["enabled"] == true
      refute Map.has_key?(row, "token")
      refute Map.has_key?(row, "credentials")
    end

    test "returns an empty list rather than inventing an actor" do
      expect(ActorsMock, :list_actors, fn -> [] end)

      assert {:ok, %{actors: []}} = call(Toolsets.server(:all), "actor_list", %{})
    end
  end
end
