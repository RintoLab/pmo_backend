defmodule RintoPMOWeb.MCP.CallerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Repo
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCPHelpers

  test "authentication projects only stable identity and the tool reads the current actor", %{
    current_actor: issuer
  } do
    actor = insert(:multica_agent)
    keys = ["tool:fact-list"]
    assert {:ok, credential, token} = MCPHelpers.issue(issuer, actor.id, keys)
    id = credential.id
    input = %{"authorization" => "Bearer #{token}"}

    assert {:ok, %{principal: %{"sub" => ^id}, auth: auth, capabilities: ^keys}} =
             Caller.authenticate(input, nil)

    assert auth == %{credential_id: id, actor_id: actor.id}

    updated = actor |> Ecto.Changeset.change(name: "Current agent name") |> Repo.update!()
    assert Caller.actor(%FastestMCP.Context{auth: auth}) == updated
  end
end
