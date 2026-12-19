defmodule RintoPMOWeb.MCP.GrantCatalogTest do
  use ExUnit.Case, async: true
  alias RintoPMO.MCPCredentials.Grants
  alias RintoPMOWeb.MCP.Capabilities

  @unmapped "tool:unclassified"
  @history ~w(tool:document-list_label_candidates tool:document-list_labels)

  test "each exact published key belongs to one cell and no unclassified key expands" do
    entries = Capabilities.catalog() |> Map.values() |> List.flatten()
    catalog = Grants.catalog([%{key: @unmapped, name: "unclassified", kind: "tool"} | entries])
    cells = catalog.metadata.cells
    assert catalog.valid
    assert length(cells) == 34

    assert Enum.sort(Enum.flat_map(cells, & &1.capability_keys)) ==
             Enum.sort(Enum.map(entries, & &1.key))

    assert Enum.frequencies_by(cells, & &1.operation) == %{
             "read" => 13,
             "write" => 10,
             "bind" => 5,
             "special" => 6
           }

    case_cells = Enum.filter(cells, &(&1.resource == "case"))

    assert Map.new(case_cells, &{&1.operation, length(&1.capability_keys)}) == %{
             "read" => 6,
             "write" => 10,
             "bind" => 2
           }

    refute Enum.any?(entries, &String.contains?(&1.key, "case-delete"))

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
  end

  test "version is insensitive to order but not to identity, and conflicts disable writes" do
    entries = Capabilities.catalog().tools
    [first | rest] = entries
    catalog = Grants.catalog(entries)
    assert catalog == Grants.catalog(Enum.reverse(entries))
    renamed = Grants.catalog([%{first | name: "renamed"} | rest])
    refute catalog.metadata.catalog_version == renamed.metadata.catalog_version

    for bad <- [first, %{first | kind: "other"}, %{first | key: "tool:document-list_labels"}] do
      invalid = Grants.catalog([bad | entries])
      refute invalid.valid
      refute invalid.metadata.completion_enabled
      assert {:error, :catalog_changed} = Grants.validate(%{}, invalid)
    end
  end
end
