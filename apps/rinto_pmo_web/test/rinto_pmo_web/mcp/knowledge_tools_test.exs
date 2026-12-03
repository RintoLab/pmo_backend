defmodule RintoPMOWeb.MCP.KnowledgeToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers
  alias RintoPMOWeb.MCP.Toolsets

  @read ~w(habit_list habit_show habit_skill_read skill_list skill_show fact_list fact_show fact_search label_list habit_label_list)
  @write ~w(habit_register habit_archive skill_record fact_register fact_propose_correction habit_label_bind habit_label_unbind label_cleanup)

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

  test "habit label tools preview and clean only unbound labels, preserving archived references" do
    server = Toolsets.server(:all)

    assert {:ok, %{"habit_id" => habit}} =
             call(server, "habit_register", %{"body" => "rule", "request_id" => "labels"})

    assert {:ok, %{id: keep_id} = keep} =
             call(server, "habit_label_bind", %{
               "id" => habit,
               "name" => "project",
               "value" => "pmo"
             })

    assert {:ok, %{id: unused_id} = unused} =
             call(server, "habit_label_bind", %{
               "id" => habit,
               "name" => "topic",
               "value" => "unused"
             })

    assert {:ok, %{id: rebound_id} = rebound} =
             call(server, "habit_label_bind", %{
               "id" => habit,
               "name" => "topic",
               "value" => "rebound"
             })

    for label_id <- [unused_id, rebound_id] do
      assert {:ok, %{unbound: true}} =
               call(server, "habit_label_unbind", %{"id" => habit, "label_id" => label_id})
    end

    assert {:ok, %{execute: false, labels: [^rebound, ^unused]}} =
             call(server, "label_cleanup", %{})

    assert {:ok, %{execute: false, labels: [^rebound, ^unused]}} =
             call(server, "label_cleanup", %{"execute" => false})

    assert {:error, %FastestMCP.Error{code: :unauthorized}} =
             call(server, "label_cleanup", %{"execute" => true}, %{
               "authorization" => "Bearer not-the-token"
             })

    assert {:error, %FastestMCP.Error{}} =
             call(server, "label_cleanup", %{"execute" => "true"})

    assert {:error, %FastestMCP.Error{}} =
             call(server, "habit_label_bind", %{
               "id" => habit,
               "label_id" => keep_id,
               "name" => "x"
             })

    assert {:ok, ^rebound} =
             call(server, "habit_label_bind", %{"id" => habit, "label_id" => rebound_id})

    assert {:ok, [%{id: ^habit, archived: true}]} =
             call(server, "habit_archive", %{"ids" => [habit]})

    assert {:ok, %{execute: true, labels: [^unused]}} =
             call(server, "label_cleanup", %{"execute" => true})

    assert {:ok, [^keep, ^rebound]} = call(server, "label_list", %{})
    assert {:ok, [^keep, ^rebound]} = call(server, "habit_label_list", %{"id" => habit})

    assert {:ok, [%{id: ^habit}]} =
             call(server, "habit_list", %{"archived" => true, "label_id" => keep_id})

    assert {:ok, []} = call(server, "habit_list", %{"label_id" => unused_id})

    assert {:ok, %{execute: true, labels: []}} =
             call(server, "label_cleanup", %{"execute" => true})
  end

  test "MCP registration preserves channel and source and refuses governance fields" do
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
