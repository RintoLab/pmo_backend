defmodule RintoPMOWeb.MCP.KnowledgeToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @read ~w(habit-list habit-show habit-list_candidates skill-list skill-show skill-export fact-list fact-show fact-list_candidates label-list)
  @write ~w(habit-register habit-confirm habit-reject habit-propose_correction skill-create fact-register fact-propose_correction fact-confirm fact-reject habit-bind_label habit-unbind_label skill-bind_label skill-unbind_label fact-bind_label fact-unbind_label label-create label-cleanup)

  test "the combined registry advertises strict schemas and separate approval tools" do
    tools = All.server([]).tools |> Map.new(&{&1.name, &1})

    for name <- @read ++ @write do
      tool = Map.fetch!(tools, name)
      assert tool.annotations[:readOnlyHint] == name in @read
      assert tool.input_schema["additionalProperties"] == false
    end

    refute Map.has_key?(tools, "confirmation_session")
  end

  # RINTO-222 review: keeps the label invariants the retired `*_label_*` tools used to cover.
  test "label-create trims and returns the existing pair; bind_label binds an existing label by id" do
    server = All

    assert {:ok, %{"habit_id" => habit, "pending_revision_id" => revision}} =
             call(server, "habit-register", %{"statement" => "rule", "request_id" => "labels"})

    assert {:ok, %{current_revision_id: ^revision, status: "confirmed"}} =
             call(server, "habit-confirm", %{
               "id" => habit,
               "revision_id" => revision,
               "expected_current_revision_id" => nil
             })

    assert {:ok, %{id: id} = label} =
             call(server, "label-create", %{"name" => "topic", "value" => "release"})

    # Explicit creation trims surrounding whitespace and returns the existing pair.
    assert {:ok, ^label} =
             call(server, "label-create", %{"name" => " topic ", "value" => " release "})

    assert {:ok, [^label]} = call(server, "label-list", %{"k" => "topic", "v" => "release"})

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
