defmodule RintoPMOWeb.MCP.GuidesTest do
  use ExUnit.Case, async: true

  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.Toolsets

  @skills_root Path.expand("../../../../../skills", __DIR__)
  @skills @skills_root |> Path.join("*/*/SKILL.md") |> Path.wildcard() |> Enum.sort()

  test "every CLI command a skill names has a row in the guide table" do
    table = Guides.commands() |> Enum.map(&prefix(&1.command)) |> MapSet.new()

    missing =
      for path <- @skills,
          command <- commands(File.read!(path)),
          not MapSet.member?(table, command) do
        {Path.basename(Path.dirname(path)), command}
      end

    assert missing == []
  end

  test "every tool the table names is assigned to a server" do
    for %{tool: tool} when is_binary(tool) <- Guides.commands() do
      assert Toolsets.known?(tool), "#{tool} has no toolset"
    end

    # A replacement that relies on tools is shown only where they all exist, so
    # a misspelled one would hide the row everywhere without failing anything.
    for %{needs: tools} <- Guides.commands(), tool <- tools do
      assert Toolsets.known?(tool), "#{tool} has no toolset"
    end
  end

  test "each row has either a tool or a replacement" do
    for row <- Guides.commands() do
      assert is_binary(row[:tool]) != is_binary(row[:replacement]),
             "row #{inspect(row[:command])} needs exactly one of :tool and :replacement"
    end
  end

  # `--help` is an argument, not a command: every explicit help invocation is
  # covered by the table's `<any command> --help` row.
  #
  # Words are separated by spaces and tabs only. `\s` would also cross a line
  # break, reading a line that ends in `rinto-pmo schedule` and a next line
  # that starts with `rinto-pmo` as the one command `schedule rinto-pmo`.
  defp commands(source) do
    source
    |> String.replace(
      ~r/rinto-pmo[ \t]+[a-z][a-z0-9-]*([ \t]+(<command>|[a-z][a-z0-9-]*))?[ \t]+--help/,
      ""
    )
    |> then(fn text ->
      ~r/rinto-pmo[ \t]+([a-z][a-z0-9-]*)(?:[ \t]+([a-z][a-z0-9-]*))?/
      |> Regex.scan(text)
      |> Enum.map(fn
        [_full, top] -> top
        [_full, top, ""] -> top
        [_full, top, subcommand] -> "#{top} #{subcommand}"
      end)
    end)
    |> Enum.uniq()
  end

  defp prefix(command) do
    case String.split(command, [" ", "\n"], trim: true) do
      [top, second | _] ->
        if String.starts_with?(second, ["<", "[", "(", "-"]),
          do: top,
          else: "#{top} #{second}"

      [top | _] ->
        top
    end
  end
end
