defmodule RintoPMOWeb.MCP.KnowledgeToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import RintoPMOWeb.MCPHelpers
  alias RintoPMOWeb.MCP.Toolsets

  @read ~w(habit_list habit_show habit_skill_read skill_list skill_show fact_list fact_show fact_search)
  @write ~w(habit_register habit_archive skill_record fact_register fact_propose_correction)

  test "all four surfaces advertise strict schemas and no human governance tools" do
    for toolset <- Toolsets.toolsets() do
      server = Toolsets.server(toolset)
      tools = server.server([]).tools |> Map.new(&{&1.name, &1})

      for name <- @read ++ @write do
        tool = Map.fetch!(tools, name)
        assert tool.annotations[:readOnlyHint] == name in @read
        assert tool.input_schema["additionalProperties"] == false
      end

      for name <-
            ~w(habit_confirm fact_confirm fact_archive fact_retry_embedding confirmation_session) do
        refute Map.has_key?(tools, name)
      end
    end
  end

  test "MCP registration preserves channel, topic and source and refuses governance fields" do
    server = Toolsets.server(:dev)
    topic = UUIDv7.generate()

    input = %{
      "body" => "Use the build checklist.",
      "request_id" => "mcp-h1",
      "source" => "RINTO-27"
    }

    assert {:ok, %{"habit_id" => id}} = call(server, "habit_register", input, caller(topic))
    assert {:ok, %{"habit_id" => ^id}} = call(server, "habit_register", input, caller(topic))

    assert {:ok,
            %{
              registered_via: %{
                "channel" => "mcp",
                "topic_id" => ^topic,
                "source" => "RINTO-27"
              },
              confirmed: false,
              archived: false
            }} = call(server, "habit_show", %{"id" => id})

    conflict = call(server, "habit_register", %{input | "body" => "new text"}, caller(topic))
    assert refusal!(conflict) =~ "409 (request_id_conflict)"

    assert {:error, %FastestMCP.Error{}} =
             call(server, "habit_register", Map.put(input, "confirmed_at", "now"), caller(topic))

    assert {:ok, %{count: 0, markdown: "", byte_length: 0}} =
             call(server, "habit_skill_read", %{})
  end
end
