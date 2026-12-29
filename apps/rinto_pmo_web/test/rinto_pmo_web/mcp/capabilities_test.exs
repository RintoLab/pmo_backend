defmodule RintoPMOWeb.MCP.CapabilitiesTest do
  use ExUnit.Case, async: false

  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.Servers.All

  @setting :mcp_legacy_key_issuance_until
  @variable "RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL"
  @runtime Path.expand("../../../../../config/runtime.exs", __DIR__)
  @suffixes ~w(list create update archive restore document_create document_update)

  setup do
    setting = Application.fetch_env(:rinto_pmo, @setting)

    previous =
      Map.new(
        [@variable, "RINTO_ENV_DIR", "DATABASE_URL", "MIX_TEST_PARTITION"],
        &{&1, System.get_env(&1)}
      )

    System.put_env(%{
      "RINTO_ENV_DIR" => "",
      "DATABASE_URL" => "ecto://localhost/rinto_pmo_config_test"
    })

    System.delete_env("MIX_TEST_PARTITION")

    on_exit(fn ->
      case setting do
        {:ok, until} -> Application.put_env(:rinto_pmo, @setting, until)
        :error -> Application.delete_env(:rinto_pmo, @setting)
      end

      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)
  end

  test "catalog keys each grant precisely their own component; legacy keys match only seven tools" do
    server = All.server([])
    catalog = Capabilities.catalog(server)
    components = server.tools ++ server.resources ++ server.resource_templates ++ server.prompts

    for %{key: key, name: name} <- catalog |> Map.values() |> List.flatten() do
      assert [%{name: ^name}] = granted(components, [key])
    end

    for offset <- [-3600, 3600], suffix <- @suffixes do
      Application.put_env(:rinto_pmo, @setting, DateTime.add(DateTime.utc_now(), offset))
      old = "tool:workset_" <> suffix
      new = "tool:draft_book-" <> suffix
      assert Capabilities.legacy_of(new) == old
      name = "draft_book-" <> suffix
      assert [%{name: ^name}] = granted(components, [old])
      assert granted(components, [old]) == granted(components, [new])
      assert Capabilities.canonical_keys([old, "tool:workset_show"]) == [new, "tool:workset_show"]
    end

    assert Capabilities.legacy_of("tool:draft_book-show_document") == nil
    assert granted(components, [nil, "tool:workset_show"]) == []
    assert granted(components, []) == []
  end

  test "only the input window accepts old keys without hiding duplicates or malformed values" do
    old = "tool:workset_list"
    new = "tool:draft_book-list"
    Application.delete_env(:rinto_pmo, @setting)
    assert Capabilities.canonicalize([old]) == {[old], []}
    Application.put_env(:rinto_pmo, @setting, DateTime.utc_now())
    assert Capabilities.canonicalize([old]) == {[old], []}
    Application.put_env(:rinto_pmo, @setting, DateTime.add(DateTime.utc_now(), 3600))
    assert Capabilities.canonicalize([old]) == {[new], [new]}
    assert Capabilities.canonicalize(nil) == {nil, []}
    assert Capabilities.canonicalize(["tool:workset_show"]) == {["tool:workset_show"], []}
    assert {[new, new], [new]} == Capabilities.canonicalize([old, new])
    assert Capabilities.validate([new, new]) == {:error, :invalid_capability_keys}
  end

  test "runtime reads an optional absolute UTC timestamp and fails closed on invalid input" do
    System.delete_env(@variable)
    assert runtime_until() == nil
    System.put_env(@variable, "2026-12-31T15:30:00Z")
    assert runtime_until() == ~U[2026-12-31 15:30:00Z]

    for value <- ["", "tomorrow", "2026-12-31T15:30:00", "2026-12-31T15:30:00+01:00"] do
      System.put_env(@variable, value)

      assert_raise RuntimeError, ~r/RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL must be/, fn ->
        runtime_until()
      end
    end
  end

  defp granted(components, keys) do
    Enum.filter(components, &Capabilities.filter(&1, %{context: %{capabilities: keys}}))
  end

  defp runtime_until do
    @runtime |> Config.Reader.read!(env: :test) |> get_in([:rinto_pmo, @setting])
  end
end
