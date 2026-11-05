defmodule RintoPMOWeb.MCP.ActorToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.ActorsMock
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Toolsets
  alias RintoPMOWeb.V1.ActorJSON

  describe "actor_list" do
    test "returns the actual single actor through the shared safe JSON view", %{
      current_actor: actor
    } do
      expect(ActorsMock, :list_actors, fn -> RintoPMO.Actors.list_actors() end)

      assert {:ok, %{actors: [row]}} = call(Toolsets.server(:dev), "actor_list", %{})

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
