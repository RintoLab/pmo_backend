defmodule RintoPMOWeb.MCP.GuidesTest do
  use ExUnit.Case, async: true

  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.Toolsets

  @skills_root Path.expand("../../../../../skills", __DIR__)
  @skills @skills_root |> Path.join("*/*/SKILL.md") |> Path.wildcard() |> Enum.sort()

  describe "native companions" do
    test "each registered skill has an embedded MCP body and keeps its metadata" do
      assert Enum.any?(@skills)

      expected_names =
        Enum.map(@skills, fn path ->
          fields = metadata(path)
          companion = Path.join(Path.dirname(path), "MCP.md")
          assert File.regular?(companion), "missing MCP-native companion: #{companion}"
          body = companion |> File.read!() |> String.trim()
          assert body != ""
          assert Guides.guide(%{"name" => fields["name"]}, %{}, :all) == body

          for toolset <- Toolsets.toolsets(), fields["name"] in Guides.names(toolset) do
            assert Guides.instructions(toolset) =~
                     "- #{fields["name"]}: #{fields["description"]}"
          end

          fields["name"]
        end)

      assert Guides.all_names() == Enum.sort(expected_names)
      refute Guides.__mix_recompile__?()
    end

    test "native guides contain no CLI commands or translation preamble" do
      for name <- Guides.all_names() do
        body = Guides.guide(%{"name" => name}, %{}, :all)
        refute body =~ ~r/rinto-pmo[ \t]+[a-z]/, name
        refute body =~ "| CLI | Tool |", name
        refute body =~ "This guide was written for", name
        refute body =~ "Flags become arguments", name
        refute body =~ "description: ", name
      end
    end

    test "both registry files and native bodies are tracked for recompilation" do
      resources =
        Guides.module_info(:attributes)
        |> Keyword.get_values(:external_resource)
        |> List.flatten()

      for path <- @skills do
        assert path in resources
        assert Path.join(Path.dirname(path), "MCP.md") in resources
      end
    end

    @tag :tmp_dir
    test "a registered skill without a native companion fails compilation clearly", %{
      tmp_dir: tmp_dir
    } do
      skill_dir = Path.join(tmp_dir, "development/rinto-task-execution")
      File.mkdir_p!(skill_dir)

      File.write!(Path.join(skill_dir, "SKILL.md"), """
      ---
      name: rinto-task-execution
      description: Fixture metadata
      ---
      This CLI body must not be used as a fallback.
      """)

      error =
        assert_raise ArgumentError, fn ->
          tmp_dir
          |> loader_source(RintoPMOWeb.MCP.GuidesMissingCompanionFixture)
          |> Code.compile_string()
        end

      assert error.message =~ "guide rinto-task-execution requires an MCP-native companion"
      assert error.message =~ Path.join(skill_dir, "MCP.md")
    end

    @tag :tmp_dir
    test "registry additions and removals trigger discovery but orphan companions do not", %{
      tmp_dir: tmp_dir
    } do
      skill_dir = Path.join(tmp_dir, "development/rinto-task-execution")
      File.mkdir_p!(skill_dir)
      skill_path = Path.join(skill_dir, "SKILL.md")

      File.write!(skill_path, """
      ---
      name: rinto-task-execution
      description: Fixture metadata
      ---
      CLI-only fixture body.
      """)

      File.write!(Path.join(skill_dir, "MCP.md"), "Native fixture body.")

      [{fixture, _bytecode}] =
        tmp_dir
        |> loader_source(RintoPMOWeb.MCP.GuidesRegistryFixture)
        |> Code.compile_string()

      assert fixture.all_names() == ["rinto-task-execution"]

      assert fixture.guide(%{"name" => "rinto-task-execution"}, %{}, :all) ==
               "Native fixture body."

      refute fixture.__mix_recompile__?()

      orphan_dir = Path.join(tmp_dir, "server/orphan")
      File.mkdir_p!(orphan_dir)
      File.write!(Path.join(orphan_dir, "MCP.md"), "An unregistered companion.")
      refute fixture.__mix_recompile__?()

      new_registry_path = Path.join(orphan_dir, "SKILL.md")
      File.write!(new_registry_path, "A newly discovered registry file.")
      assert fixture.__mix_recompile__?()
      File.rm!(new_registry_path)
      refute fixture.__mix_recompile__?()

      File.rm!(skill_path)
      assert fixture.__mix_recompile__?()
    end

    test "guide tool references resolve to registered tools" do
      registered = Toolsets.server(:all).server([]).tools |> Enum.map(& &1.name) |> MapSet.new()

      for name <- Guides.all_names() do
        body = Guides.guide(%{"name" => name}, %{}, :all)
        references = referenced_tools(body)
        assert references != [], "#{name} should reference the tools its workflow uses"

        for tool <- references ++ explicit_calls(body) do
          assert Toolsets.known?(tool), "#{name} mentions unknown callable tool #{tool}"
          assert MapSet.member?(registered, tool), "#{name} references unregistered tool #{tool}"
        end
      end
    end

    test "reference extraction does not infer tools from schema fields or snake_case values" do
      body = """
      Call `doc_show` with `document_id`, `working: true` and `topic_id`.
      Values such as `task_not_yours`, `in_progress` and `ordinary_snake_case` are not tools.
      Explicit invocation syntax is unambiguous: `unknown_tool(document_id)`.
      """

      assert referenced_tools(body) == ["doc_show"]
      assert explicit_calls(body) == ["unknown_tool"]
      refute Toolsets.known?("unknown_tool")
    end

    test "focused responses name exactly the referenced tools unavailable on that endpoint" do
      for toolset <- Toolsets.toolsets(), name <- Guides.names(toolset) do
        body = Guides.guide(%{"name" => name}, %{}, :all)
        response = Guides.guide(%{"name" => name}, %{}, toolset)

        unavailable =
          body
          |> referenced_tools()
          |> Enum.reject(&Toolsets.includes?(toolset, &1))
          |> Enum.sort()

        case unavailable do
          [] ->
            assert response == body

          tools ->
            [notice, ^body] = String.split(response, "\n---\n\n", parts: 2)
            assert notice =~ "Toolset scope:"
            assert notice =~ "unavailable in the #{Toolsets.label(toolset)} toolset"
            assert notice =~ "Do not call them on this endpoint"
            assert notice =~ "`/mcp/all`"
            assert inline_code(notice) -- ["/mcp/all"] == tools
        end
      end
    end
  end

  describe "guide registration" do
    test "each endpoint's schema and description advertise only its guides" do
      for toolset <- Toolsets.toolsets() do
        tool = Toolsets.server(toolset).server([]).tools |> Enum.find(&(&1.name == "guide"))
        names = Guides.names(toolset)
        assert names == Enum.sort(names)
        assert tool.input_schema["properties"]["name"]["enum"] == names
        assert tool.input_schema["required"] == ["name"]
        assert tool.input_schema["additionalProperties"] == false

        for name <- names, do: assert(tool.description =~ "- #{name}: ")

        for name <- Guides.all_names() -- names do
          refute tool.description =~ "- #{name}: "

          assert %FastestMCP.Tools.Result{is_error: true} =
                   Guides.guide(%{"name" => name}, %{}, toolset)
        end
      end
    end

    test "an unknown guide returns an error rather than another guide" do
      assert %FastestMCP.Tools.Result{is_error: true} =
               Guides.guide(%{"name" => "not-a-registered-guide"}, %{}, :all)
    end
  end

  describe "instructions" do
    test "explain actor discovery and topic creation only where offered" do
      for toolset <- Toolsets.toolsets() do
        instructions = Guides.instructions(toolset)
        assert instructions =~ "`actor_list`"
        assert instructions =~ "before assigning tasks"
        assert instructions =~ "does not change the caller's identity"
        refute instructions =~ "choosing an AI actor"
        refute instructions =~ "discovered AI actor"

        if Toolsets.includes?(toolset, "topic_create") do
          assert instructions =~ "Use `topic_create`"
          assert instructions =~ "with a title"
          assert instructions =~ "cold topic attributed to the caller"

          assert instructions =~
                   "without starting a model, sending a message or binding the connection"

          assert instructions =~ "returned `topic.id` explicitly as `topic_id`"
          assert instructions =~ "must reuse that existing topic, not create another"
        else
          refute instructions =~ "`topic_create`"
          assert instructions =~ "cannot create topics"
        end
      end
    end

    test "preserve topic attribution, the fixed topic header and human review" do
      for toolset <- Toolsets.toolsets() do
        instructions = Guides.instructions(toolset)
        assert instructions =~ "as the actor the caller's token names"
        assert instructions =~ "sign the work as the topic's rather than the caller's"
        assert instructions =~ "a proposal must"
        assert instructions =~ "already carries a topic header"
        assert instructions =~ "cannot be switched to another topic"
        assert instructions =~ "never bypasses human review"
        assert instructions =~ "call `guide` with its name"
      end
    end
  end

  defp metadata(path) do
    [_, frontmatter, _] = path |> File.read!() |> String.split(~r/^---\s*$/m, parts: 3)

    Map.new(String.split(frontmatter, "\n", trim: true), fn line ->
      [key, value] = String.split(line, ":", parts: 2)
      {String.trim(key), String.trim(value)}
    end)
  end

  defp inline_code(body) do
    ~r/`([^`\n]+)`/ |> Regex.scan(body, capture: :all_but_first) |> List.flatten()
  end

  defp loader_source(skills_root, fixture) do
    __DIR__
    |> Path.join("../../../lib/rinto_pmo_web/mcp/guides.ex")
    |> File.read!()
    |> String.replace(
      "defmodule RintoPMOWeb.MCP.Guides do",
      "defmodule #{inspect(fixture)} do"
    )
    |> String.replace(~r/@skills_root Path.expand[^\n]+/, "@skills_root #{inspect(skills_root)}")
  end

  defp referenced_tools(body) do
    body
    |> inline_code()
    |> Enum.flat_map(&Regex.scan(~r/\b[a-z][a-z0-9_]*\b/, &1))
    |> List.flatten()
    |> Enum.filter(&Toolsets.known?/1)
    |> Enum.uniq()
  end

  defp explicit_calls(body) do
    body
    |> inline_code()
    |> Enum.flat_map(&Regex.scan(~r/\b([a-z][a-z0-9_]*)\s*\(/, &1, capture: :all_but_first))
    |> List.flatten()
    |> Enum.uniq()
  end
end
