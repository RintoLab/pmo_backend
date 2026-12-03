defmodule RintoPMOWeb.MCP.KnowledgeToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers
  alias RintoPMOWeb.MCP.Toolsets

  @read ~w(habit_list habit_show habit_skill_read skill_list skill_show fact_list fact_show fact_search label_list habit_label_list skill_label_list)
  @write ~w(habit_register habit_archive skill_record fact_register fact_propose_correction habit_label_bind habit_label_unbind skill_label_bind skill_label_unbind label_cleanup)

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

  test "shared labels classify habits and skills independently of recorded provenance" do
    server = Toolsets.server(:all)

    assert {:ok, %{"habit_id" => habit}} =
             call(server, "habit_register", %{"body" => "rule", "request_id" => "skill-label"})

    pair = %{"name" => "topic", "value" => "release"}

    assert {:ok, %{id: label_id} = label} =
             call(server, "habit_label_bind", Map.put(pair, "id", habit))

    assert {:ok, %{skill_id: skill}} =
             call(server, "skill_record", %{
               "name" => "Release workflow",
               "artifact_ref" => "skills/release",
               "habit_ids" => [habit]
             })

    assert {:ok, %{skill_id: other}} =
             call(server, "skill_record", %{
               "name" => "Another workflow",
               "artifact_ref" => "skills/other",
               "habit_ids" => [habit]
             })

    assert {:ok, []} = call(server, "skill_label_list", %{"id" => skill})
    assert {:ok, []} = call(server, "skill_list", %{"label_id" => label_id})

    bind_by_id = %{"id" => skill, "label_id" => label_id}
    assert {:ok, ^label} = call(server, "skill_label_bind", bind_by_id)

    assert {:ok, ^label} =
             call(
               server,
               "skill_label_bind",
               %{pair | "value" => " release "} |> Map.put("id", skill)
             )

    assert {:ok, [^label]} = call(server, "skill_label_list", %{"id" => skill})
    assert {:ok, [^label]} = call(server, "label_list", %{})
    assert {:ok, [%{id: ^habit}]} = call(server, "habit_list", %{"label_id" => label_id})
    assert {:ok, all} = call(server, "skill_list", %{})
    assert Enum.map(all, & &1.id) == Enum.sort([skill, other])
    assert {:ok, ^all} = call(server, "skill_list", %{"label_id" => nil})

    assert {:ok, %{unbound: true}} =
             call(server, "habit_label_unbind", %{"id" => habit, "label_id" => label_id})

    assert {:ok, []} = call(server, "habit_list", %{"label_id" => label_id})
    assert {:ok, [%{id: ^skill}]} = call(server, "skill_list", %{"label_id" => label_id})
    assert {:ok, %{execute: false, labels: []}} = call(server, "label_cleanup", %{})

    assert {:ok, %{execute: true, labels: []}} =
             call(server, "label_cleanup", %{"execute" => true})

    assert {:ok, %{unbound: true}} = call(server, "skill_label_unbind", bind_by_id)
    assert {:ok, %{unbound: false}} = call(server, "skill_label_unbind", bind_by_id)
    assert {:ok, %{execute: false, labels: [^label]}} = call(server, "label_cleanup", %{})

    assert {:ok, %{execute: true, labels: [^label]}} =
             call(server, "label_cleanup", %{"execute" => true})

    assert {:ok, []} = call(server, "skill_list", %{"label_id" => label_id})
    assert {:ok, ^all} = call(server, "skill_list", %{})
    assert {:ok, %{habits: [%{id: ^habit}]}} = call(server, "skill_show", %{"id" => skill})
  end

  test "skill label tools retain the habit selector, refusal and authentication contracts" do
    server = Toolsets.server(:dev)
    unknown = UUIDv7.generate()

    assert {:ok, %{"habit_id" => habit}} =
             call(server, "habit_register", %{"body" => "rule", "request_id" => "validation"})

    assert {:ok, %{skill_id: skill}} =
             call(server, "skill_record", %{
               "name" => "Published skill",
               "artifact_ref" => "skills/published",
               "habit_ids" => [habit]
             })

    by_pair = %{"id" => skill, "name" => "topic", "value" => "release"}

    assert {:error, %FastestMCP.Error{code: :unauthorized}} =
             call(server, "skill_label_bind", by_pair, %{"authorization" => "Bearer wrong"})

    for args <- [Map.put(by_pair, "label_id", unknown), Map.delete(by_pair, "value")] do
      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(server, "skill_label_bind", args)
    end

    for args <- [%{by_pair | "value" => "  "}, %{"id" => skill, "label_id" => "bad-uuid"}] do
      assert refusal!(call(server, "skill_label_bind", args)) =~ "422 (validation_error)"
    end

    for {name, args} <- [
          {"skill_label_list", %{"id" => unknown}},
          {"skill_label_unbind", %{"id" => unknown, "label_id" => unknown}},
          {"skill_label_bind", %{by_pair | "id" => unknown}},
          {"skill_label_bind", %{"id" => skill, "label_id" => unknown}}
        ] do
      assert refusal!(call(server, name, args)) =~ "404 (not_found)"
    end

    assert {:ok, []} = call(server, "label_list", %{})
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
