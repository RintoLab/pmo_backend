defmodule RintoPMOWeb.MCP.KnowledgeToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @read ~w(habit-list habit-show habit-list_candidates skill-list skill-show skill-export fact-list fact-show fact-list_candidates label-list property-list)
  @write ~w(habit-register habit-confirm habit-reject habit-propose_correction skill-create fact-register fact-propose_correction fact-confirm fact-reject habit-bind_label habit-unbind_label skill-bind_label skill-unbind_label fact-bind_label fact-unbind_label property-write)

  test "the combined registry advertises strict schemas and separate approval tools" do
    tools = All.server([]).tools |> Map.new(&{&1.name, &1})

    for name <- @read ++ @write do
      tool = Map.fetch!(tools, name)
      assert tool.annotations[:readOnlyHint] == name in @read
      assert tool.input_schema["additionalProperties"] == false
    end

    assert %{destructiveHint: true, readOnlyHint: false, idempotentHint: false} =
             tools["property-write"].annotations

    refute Map.has_key?(tools, "confirmation_session")
  end

  # RINTO-222 review: keeps the label invariants the retired `*_label_*` tools used to cover.
  test "property-write trims and creates options; bind_label binds an existing label by id" do
    server = All

    assert {:ok, %{"habit_id" => habit, "pending_revision_id" => revision}} =
             call(server, "habit-register", %{"statement" => "rule", "request_id" => "labels"})

    assert {:ok, %{current_revision_id: ^revision, status: "confirmed"}} =
             call(server, "habit-confirm", %{
               "id" => habit,
               "revision_id" => revision,
               "expected_current_revision_id" => nil
             })

    assert {:ok, %{property: %{options: [%{id: id}]}}} =
             call(server, "property-write", %{
               "action" => "create",
               "name" => " topic ",
               "options" => [%{"value" => " release "}]
             })

    assert {:ok, [%{id: ^id, position: 0}]} =
             call(server, "label-list", %{"k" => "topic", "v" => "release"})

    label = %{id: id, name: "topic", value: "release"}

    # Binding resolves the label by id without creating one, and is idempotent.
    bind = %{"id" => habit, "label_id" => id}
    assert {:ok, ^label} = call(server, "habit-bind_label", bind)
    assert {:ok, ^label} = call(server, "habit-bind_label", bind)
    assert {:ok, [%{habit_id: ^habit}]} = call(server, "habit-list", %{"label_ids" => [id]})

    assert {:ok, %{unbound: true}} = call(server, "habit-unbind_label", bind)
    assert {:ok, %{unbound: false}} = call(server, "habit-unbind_label", bind)
    assert {:ok, []} = call(server, "habit-list", %{"label_ids" => [id]})
  end
end
