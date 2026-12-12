defmodule RintoPMO.Knowledge.SkillExportTest do
  use ExUnit.Case, async: true

  alias RintoPMO.Knowledge.SkillExport

  @skill %{name: "requirement-discovery", summary: "梳理需求与验收标准", body: "\n# 正文\r\n末行  "}

  test "leaves a plain header and every body byte unchanged" do
    assert {:ok, %{format: "markdown", filename: "SKILL.md", content: text}} =
             SkillExport.render(@skill, "markdown")

    assert text ==
             "---\nname: requirement-discovery\ndescription: 梳理需求与验收标准\n---\n" <> @skill.body

    assert parse(text) == {@skill.name, @skill.summary, @skill.body}
  end

  test "does not strip a body header, slugify the name, or shorten the summary" do
    skill = %{
      name: "非 Slug 名称",
      summary: String.duplicate("s", 1100),
      body: "---\r\nname: legacy\r\n---\r\n# Text\r\n\r\n"
    }

    assert {:ok, %{content: text}} = SkillExport.render(skill, "markdown")
    assert parse(text) == {skill.name, skill.summary, skill.body}
  end

  test "YAML round-trips special characters and scalars that resemble other types" do
    for summary <- [
          "  中文: \"quoted\" and 'apostrophe' \\ literal\r\n\tline\u0001\u0085\u2028\u2029\uFEFF 🚀  ",
          "x: y",
          "a # comment",
          "",
          "null",
          "off",
          "1e3",
          "0o777",
          "2026-12-10",
          "2026-12-10 14:25:00",
          "[a, b]",
          "|",
          nil
        ] do
      skill = %{@skill | name: "false", summary: summary}
      assert {:ok, %{content: text}} = SkillExport.render(skill, "markdown")
      assert parse(text) == {skill.name, summary, skill.body}
    end
  end

  test "quotes ambiguous scalars in both fields and preserves their decoded string bytes" do
    for text <- [
          "<<",
          "1e1_0",
          "<<: *a",
          "= ",
          "--- ",
          "? x",
          "@x",
          "`x`",
          "%x",
          "&x",
          "*x",
          "!x",
          "|x",
          ">x",
          "[a]",
          "{a}",
          "#x",
          ",x",
          "1_000",
          ".5",
          "+1",
          "2026-12"
        ] do
      assert {:ok, %{content: markdown}} =
               SkillExport.render(%{@skill | name: text, summary: text}, "markdown")

      # Some readers already treat a subset of these bare forms as strings.
      # Require quotes as well so the regression is checked on yamerl alone.
      assert String.starts_with?(markdown, "---\nname: \""), inspect(text)
      assert String.contains?(markdown, "\ndescription: \""), inspect(text)
      assert parse(markdown) === {text, text, @skill.body}, inspect(text)
    end
  end

  @tag :tmp_dir
  test "archives just the rendered SKILL.md with fixed metadata", %{tmp_dir: tmp_dir} do
    assert {:ok, %{content: text}} = SkillExport.render(@skill, "markdown")

    assert {:ok, %{format: "archive", filename: "skill.zip", content_base64: base64}} =
             SkillExport.render(@skill, "archive")

    assert {:ok, %{content_base64: ^base64}} = SkillExport.render(@skill, "archive")
    bytes = Base.decode64!(base64)
    path = Path.join(tmp_dir, "skill.zip")
    File.write!(path, bytes)

    assert {:ok, [{~c"SKILL.md", ^text}]} = :zip.extract(String.to_charlist(path), [:memory])

    # STORE (method 0), 1980-01-01 00:00:00 (DOS time 0, DOS date 33), no extras.
    assert <<"PK", 3, 4, _version::16, _flags::16, 0::16, 0::16, 33::little-16, _crc::32,
             _compressed_size::32, _size::32, 8::little-16, 0::16, "SKILL.md", _rest::binary>> =
             bytes
  end

  test "missing and empty files preserve pre-migration ZIP bytes including null summaries" do
    for {summary, digest} <- [
          {nil, "0092f234b68fb52aa1822042bd51df213c0308282738eaeba2fb5265997ca4ed"},
          {@skill.summary, "5de265bedcd345a9da87f7e79fbd4535b21ce360cc883d2004acab83b92a714e"}
        ],
        skill <- [@skill, Map.put(@skill, :files, [])] do
      assert {:ok, %{content_base64: archive}} =
               SkillExport.render(%{skill | summary: summary}, "archive")

      assert Base.encode16(:crypto.hash(:sha256, Base.decode64!(archive)), case: :lower) == digest
    end
  end

  test "archive has a fixed entry first, then sorted verbatim files without directory entries" do
    files = [
      %{path: "配置/说明.md", content: "---\r\n# 中文\r\n"},
      %{path: "scripts/cleanup.sh", content: "echo test\n"},
      %{path: "SKILL.md.bak/a", content: ""}
    ]

    skill = Map.put(@skill, :files, files)
    assert {:ok, %{content: markdown} = plain} = SkillExport.render(@skill, "markdown")
    assert {:ok, ^plain} = SkillExport.render(skill, "markdown")
    assert {:ok, %{content_base64: encoded}} = SkillExport.render(skill, "archive")

    assert {:ok, %{content_base64: ^encoded}} =
             SkillExport.render(%{skill | files: Enum.reverse(files)}, "archive")

    assert {:ok, entries} = :zip.extract(Base.decode64!(encoded), [:memory])

    assert entries == [
             {~c"SKILL.md", markdown}
             | Enum.map(Enum.reverse(files), &{String.to_charlist(&1.path), &1.content})
           ]
  end

  test "does not return a partial archive for invalid persisted data" do
    for paths <- [["../a"], ["SKILL.md/a.txt"], ["Skill.Md/sub/a"], ["a", "A"], ["a", "a/b"]] do
      skill = Map.put(@skill, :files, Enum.map(paths, &%{path: &1, content: ""}))
      assert {:error, :internal_server_error} = SkillExport.render(skill, "archive")
    end
  end

  defp parse("---\n" <> text) do
    [fields, body] = String.split(text, "\n---\n", parts: 2)
    [[{~c"name", name}, {~c"description", summary}]] = :yamerl_constr.string(fields)
    {unicode(name), unicode(summary), body}
  end

  defp unicode(:null), do: nil
  defp unicode(chars) when is_list(chars), do: :unicode.characters_to_binary(chars)
end
