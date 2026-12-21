defmodule RintoPMOWeb.MCP.GrantCatalogTest do
  use ExUnit.Case, async: true
  alias RintoPMO.MCPCredentials.Grants
  alias RintoPMOWeb.MCP.Capabilities

  @unmapped "tool:unclassified"
  @history ~w(tool:document-list_label_candidates tool:document-list_labels tool:reference-resolve)

  test "each exact published key belongs to one cell and no unclassified key expands" do
    entries = Capabilities.catalog() |> Map.values() |> List.flatten()
    catalog = Grants.catalog([%{key: @unmapped, name: "unclassified", kind: "tool"} | entries])
    cells = catalog.metadata.cells
    assert catalog.valid
    assert catalog.metadata.mapping_version == "r8.5"
    assert length(cells) == 42
    assert length(entries) == 100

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

    refute Enum.any?(entries, &(&1.key == "tool:business-search"))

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
             "read" => 17,
             "write" => 11,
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
             "read" => 46,
             "write" => 27,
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
          %{first | key: "tool:reference-resolve"}
        ] do
      invalid = Grants.catalog([bad | entries])
      refute invalid.valid
      refute invalid.metadata.completion_enabled
      assert {:error, :catalog_changed} = Grants.validate(%{}, invalid)
    end
  end
end
