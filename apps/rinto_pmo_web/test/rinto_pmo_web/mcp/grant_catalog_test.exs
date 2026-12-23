defmodule RintoPMOWeb.MCP.GrantCatalogTest do
  use ExUnit.Case, async: true
  alias RintoPMO.MCPCredentials.Grants
  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.Servers.All

  @unmapped "tool:unclassified"
  @history ~w(tool:document-list_label_candidates tool:document-list_labels tool:reference-resolve
             tool:fact-list_candidates tool:habit-list_candidates)

  test "each exact published key belongs to one cell and no unclassified key expands" do
    entries = Capabilities.catalog() |> Map.values() |> List.flatten()
    catalog = Grants.catalog([%{key: @unmapped, name: "unclassified", kind: "tool"} | entries])
    cells = catalog.metadata.cells
    assert catalog.valid
    assert catalog.metadata.mapping_version == "r8.7"
    assert length(cells) == 50
    assert length(entries) == 110

    assert %{
             resource: "draft_book_history",
             operation: "read",
             capability_keys: ~w(tool:draft_book-list_revisions tool:draft_book-get_revision)
           } in cells

    assert %{
             resource: "draft_book_annotation",
             operation: "read",
             capability_keys: ["tool:draft_book-list_annotations"]
           } in cells

    assert %{
             resource: "draft_book_annotation",
             operation: "write",
             capability_keys:
               ~w(tool:draft_book-create_annotation tool:draft_book-reply_annotation)
           } in cells

    assert %{
             resource: "business_search",
             operation: "read",
             capability_keys: ["tool:business-search"]
           } in cells

    refute "tool:business-search" in Grants.complete(
             ~w(tool:document-search tool:fact-list tool:habit-show),
             cells
           )

    for {resource, operation, tool} <- [
          {"document_category", "read", "document-list_categories"},
          {"document_category", "bind", "document-set_category"},
          {"document_history", "read", "document-list_revisions"},
          {"document_search", "read", "document-search"}
        ] do
      assert %{resource: resource, operation: operation, capability_keys: ["tool:" <> tool]} in cells
    end

    assert Enum.sort(Enum.flat_map(cells, & &1.capability_keys)) ==
             Enum.sort(Enum.map(entries, & &1.key))

    assert Enum.frequencies_by(cells, & &1.operation) == %{
             "read" => 22,
             "write" => 14,
             "bind" => 6,
             "special" => 8
           }

    assert %{operation: "special", capability_keys: keys} =
             Enum.find(cells, &(&1.resource == "case" and &1.operation == "special"))

    assert Enum.sort(keys) == ~w(tool:case-unvoid tool:case-void)
    refute Enum.any?(entries, &(&1.key == "tool:case-delete"))

    key_counts =
      Enum.reduce(cells, %{}, fn cell, acc ->
        Map.update(
          acc,
          cell.operation,
          length(cell.capability_keys),
          &(&1 + length(cell.capability_keys))
        )
      end)

    assert key_counts == %{
             "read" => 50,
             "write" => 33,
             "bind" => 11,
             "special" => 16
           }

    assert Enum.find(cells, &(&1.resource == "reference")) == %{
             resource: "reference",
             operation: "special",
             capability_keys: ["tool:link-convert"]
           }

    for cell <- cells do
      assert Grants.complete([], cells) == []
      assert Grants.complete([@unmapped], cells) == [@unmapped]

      for subset <- subsets(cell.capability_keys), retired <- subsets(@history) do
        check_subset(subset, retired, cell, catalog)
      end
    end
  end

  test "OpenAPI documents the published MCP search shape and its independent cell" do
    path = Path.expand("../../../../../openapi.yaml", __DIR__)

    [spec] =
      :yamerl_constr.file(String.to_charlist(path), [:str_node_as_binary, map_node_format: :map])

    assert %{
             "name" => "business-search",
             "capability_key" => "tool:business-search",
             "credential_cell" => %{
               "resource" => "business_search",
               "operation" => "read",
               "mapping_version" => "r8.7"
             },
             "input_schema" => %{"$ref" => "#/components/schemas/BusinessSearchMCPInput"},
             "structured_result" => %{"$ref" => "#/components/schemas/BusinessSearchPage"}
           } = get_in(spec, ["paths", "/business-search", "x-mcp-tool"])

    tool = Enum.find(All.server([]).tools, &(&1.name == "business-search"))
    documented = get_in(spec, ["components", "schemas", "BusinessSearchMCPInput"])
    assert comparable_search_schema(tool.input_schema) == comparable_search_schema(documented)
  end

  defp comparable_search_schema(schema) do
    update_in(schema, ["properties"], fn props ->
      props
      |> Map.new(fn {key, property} -> {key, Map.delete(property, "description")} end)
      |> update_in(["sources", "items"], fn item ->
        item |> Map.delete("description") |> Map.update!("enum", &Enum.sort/1)
      end)
    end)
  end

  defp subsets([]), do: [[]]

  defp subsets([key | rest]) do
    tail = subsets(rest)
    tail ++ Enum.map(tail, &[key | &1])
  end

  defp check_subset(subset, retired, cell, catalog) do
    row = %{
      id: "id",
      actor_id: "actor",
      grant_revision: 9_007_199_254_740_993,
      capability_keys: [@unmapped | subset ++ retired]
    }

    base = Grants.project(row, catalog)
    assert base.grant_revision == "9007199254740993"
    assert base.write_block == nil
    assert base.retired_capability_keys == Enum.sort(retired)
    target = Grants.complete(base.capability_keys, catalog.metadata.cells)
    expected = if subset == [], do: [], else: cell.capability_keys
    assert target == Enum.sort([@unmapped | expected])
    assert Grants.complete(target, catalog.metadata.cells) == target

    if cell.resource != "reference" do
      refute "tool:link-convert" in target
    end
  end

  test "version is insensitive to order but not to identity, and conflicts disable writes" do
    entries = Capabilities.catalog().tools
    [first | rest] = entries
    catalog = Grants.catalog(entries)
    assert catalog == Grants.catalog(Enum.reverse(entries))
    renamed = Grants.catalog([%{first | name: "renamed"} | rest])
    refute catalog.metadata.catalog_version == renamed.metadata.catalog_version

    for bad <- [
          first,
          %{first | kind: "other"},
          %{first | key: "tool:document-list_labels"},
          %{first | key: "tool:reference-resolve"},
          %{first | key: "tool:fact-list_candidates"},
          %{first | key: "tool:habit-list_candidates"}
        ] do
      invalid = Grants.catalog([bad | entries])
      refute invalid.valid
      refute invalid.metadata.completion_enabled
      assert {:error, :catalog_changed} = Grants.validate(%{}, invalid)
    end
  end
end
