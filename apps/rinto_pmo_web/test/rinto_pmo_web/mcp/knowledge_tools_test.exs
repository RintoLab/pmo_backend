defmodule RintoPMOWeb.MCP.KnowledgeToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @read ~w(habit-list habit-show habit-list_candidates skill-list skill-show fact-list fact-show fact-list_candidates label-list)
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
end
