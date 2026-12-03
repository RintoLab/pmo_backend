defmodule RintoPMOWeb.MCP.SearchToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.SearchMock
  alias RintoPMOWeb.MCP.Toolsets

  @server Toolsets.server(:all)

  defp result(fields) do
    Map.merge(
      %{
        uri: "rinto://block/#{UUIDv7.generate()}",
        type: "block",
        title: "部署步骤",
        excerpt: "先确认 systemd unit",
        document_id: nil,
        document_title: nil,
        score: 0.9,
        archived: false
      },
      fields
    )
  end

  describe "search" do
    test "searches one kind with the REST scope parser and returns addressable results" do
      project_id = UUIDv7.generate()
      requirement_id = UUIDv7.generate()
      found = result(%{document_id: UUIDv7.generate(), document_title: "上线流程"})

      expect(SearchMock, :search, fn "部署", opts ->
        assert opts[:type] == "block"
        assert opts[:project_id] == project_id
        assert opts[:kind] == :spec
        assert opts[:requirement_id] == requirement_id
        assert opts[:limit] == 5
        assert opts[:recall_limit] == 20
        assert opts[:include_archived] == true
        {:ok, [found]}
      end)

      assert {:ok, %{results: [row]}} =
               call(@server, "search", %{
                 "q" => "部署",
                 "type" => "block",
                 "project_id" => project_id,
                 "kind" => "spec",
                 "requirement_id" => requirement_id,
                 "limit" => 5,
                 "recall_limit" => 20,
                 "include_archived" => true
               })

      assert row["uri"] == found.uri
      assert row["title"] == "部署步骤"
      assert row["document_title"] == "上线流程"
      assert row["score"] == 0.9
    end

    test "refuses document filters for a type they do not narrow" do
      assert refusal!(call(@server, "search", %{"q" => "部署", "type" => "task", "kind" => "spec"})) =~
               "document filters require document, block or annotation"
    end

    test "takes the type list from the search context, not a hand-written copy" do
      schema = @server.server([])
      tool = Enum.find(schema.tools, &(&1.name == "search"))

      assert tool.input_schema["properties"]["type"]["enum"] ==
               RintoPMO.Search.searchable_types()
    end
  end
end
