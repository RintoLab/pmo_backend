defmodule RintoPMOWeb.MCP.KnowledgeToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers
  alias RintoPMOWeb.MCP.Toolsets

  @read ~w(habit_list habit_show habit_skill_read habit_search skill_list skill_show fact_list fact_show fact_search fact_skill_read label_list habit_label_list skill_label_list fact_label_list)
  @write ~w(habit_register habit_archive habit_confirm habit_update skill_submit skill_update skill_confirm skill_review_source fact_register fact_propose_correction fact_confirm fact_archive fact_retry_embedding habit_label_bind habit_label_unbind skill_label_bind skill_label_unbind fact_label_bind fact_label_unbind label_create label_cleanup)

  test "all four surfaces advertise strict schemas and separate approval tools" do
    for toolset <- Toolsets.toolsets() do
      server = Toolsets.server(toolset)
      tools = server.server([]).tools |> Map.new(&{&1.name, &1})

      for name <- @read ++ @write do
        tool = Map.fetch!(tools, name)
        assert tool.annotations[:readOnlyHint] == name in @read
        assert tool.input_schema["additionalProperties"] == false
      end

      refute Map.has_key?(tools, "confirmation_session")
    end
  end

  test "habit label tools preview and clean only unbound labels, preserving archived references" do
    server = Toolsets.server(:all)

    assert {:ok, %{"habit_id" => habit}} =
             call(server, "habit_register", %{"body" => "rule", "request_id" => "labels"})

    %{id: keep_id} = keep = create_label(server, "project", "pmo")
    %{id: unused_id} = unused = create_label(server, "topic", "unused")
    %{id: rebound_id} = rebound = create_label(server, "topic", "rebound")

    for label <- [keep, unused, rebound] do
      assert {:ok, ^label} =
               call(server, "habit_label_bind", %{"id" => habit, "label_id" => label.id})
    end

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

    %{id: label_id} = label = create_label(server, "topic", "release")

    assert {:ok, ^label} =
             call(server, "habit_label_bind", %{"id" => habit, "label_id" => label_id})

    assert {:ok, %{confirmed: true}} =
             call(server, "habit_confirm", %{"id" => habit, "expected_content_seq" => 1})

    skill = submit_skill(server, "Release workflow", [habit])
    other = submit_skill(server, "Another workflow", [habit])

    for id <- [skill, other] do
      assert {:ok, %{status: "confirmed"}} =
               call(server, "skill_confirm", %{"id" => id, "expected_content_seq" => 1})
    end

    assert {:ok, []} = call(server, "skill_label_list", %{"id" => skill})
    assert {:ok, []} = call(server, "skill_list", %{"label_id" => label_id})

    bind_by_id = %{"id" => skill, "label_id" => label_id}
    assert {:ok, ^label} = call(server, "skill_label_bind", bind_by_id)

    assert ^label = create_label(server, "topic", " release ")
    assert {:ok, ^label} = call(server, "skill_label_bind", bind_by_id)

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
    assert {:ok, %{sources: [%{habit_id: ^habit}]}} = call(server, "skill_show", %{"id" => skill})
  end

  test "skill label tools retain the habit selector, refusal and authentication contracts" do
    server = Toolsets.server(:dev)
    unknown = UUIDv7.generate()

    skill = submit_skill(server, "Candidate skill", [])

    by_pair = %{"id" => skill, "name" => "topic", "value" => "release"}

    assert {:error, %FastestMCP.Error{code: :unauthorized}} =
             call(server, "skill_label_bind", by_pair, %{"authorization" => "Bearer wrong"})

    for args <- [Map.put(by_pair, "label_id", unknown), Map.delete(by_pair, "value")] do
      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(server, "skill_label_bind", args)
    end

    assert refusal!(call(server, "label_create", %{"name" => "topic", "value" => "  "})) =~
             "422 (validation_error)"

    assert refusal!(call(server, "skill_label_bind", %{"id" => skill, "label_id" => "bad-uuid"})) =~
             "422 (validation_error)"

    for {name, args} <- [
          {"skill_label_list", %{"id" => unknown}},
          {"skill_label_unbind", %{"id" => unknown, "label_id" => unknown}},
          {"skill_label_bind", %{"id" => unknown, "label_id" => unknown}},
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

  defp create_label(server, name, value) do
    assert {:ok, label} = call(server, "label_create", %{"name" => name, "value" => value})
    label
  end

  defp submit_skill(server, name, habits) do
    sources = Enum.map(habits, &%{"habit_id" => &1, "content_seq" => 1, "fully_covered" => true})

    assert {:ok, %{"skill_id" => id}} =
             call(server, "skill_submit", %{
               "name" => name,
               "body" => name,
               "request_id" => name,
               "sources" => sources
             })

    id
  end
end
