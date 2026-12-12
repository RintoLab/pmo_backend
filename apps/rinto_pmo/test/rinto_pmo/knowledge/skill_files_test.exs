defmodule RintoPMO.Knowledge.SkillFilesTest do
  use ExUnit.Case, async: true

  alias RintoPMO.Knowledge.{SkillFiles, SkillRevisions}

  test "requires exactly two string fields; never guesses inheritance from an explicit value" do
    for files <- [
          nil,
          :inherit,
          "a",
          [nil],
          [%{}],
          [%{path: "a"}],
          [%{content: ""}],
          [%{path: "a", content: "", mode: 1}],
          [%{"path" => "a", "content" => "", "extra" => true}],
          [%{path: 1, content: ""}]
        ] do
      assert {:error, :validation_error, %{files: [_]}} =
               SkillRevisions.create(%{name: "N", summary: "S", body: "B", files: files}, %{})
    end

    for content <- [nil, 0, <<255>>, "a\0b"] do
      assert {:error, :validation_error, %{files: [_]}} =
               SkillFiles.parse([%{path: "a", content: content}])
    end

    for body <- [" ", <<255>>, "a\0b"] do
      assert {:error, :validation_error, %{body: [_]}} =
               SkillRevisions.create(%{name: "N", summary: "S", body: body}, %{})
    end
  end

  test "refuses unsafe paths both on input and when rendering corrupted snapshots" do
    for path <- [
          "",
          <<255>>,
          "/abs",
          "C:/win",
          "d:rel",
          "a\\b",
          "a\0",
          "a\nb",
          <<127>>,
          "x//b",
          "d/",
          ".",
          "./a",
          "..",
          "a/../b",
          "a/./b",
          "a/ b",
          "a /b",
          String.duplicate("é", 128),
          String.duplicate("a/", 256) <> "x",
          "SKILL.md",
          "skill.MD",
          "SKILL.md/a.txt",
          "Skill.Md/sub/a"
        ] do
      reject([path])
    end

    for pair <- [["a", "a"], ["Dir/A", "dir/a"], ["é", "e\u0301"], ["d", "D/x/y"]] do
      reject(pair)
      reject(Enum.reverse(pair))
    end
  end

  test "bounds the original bytes, not an expanded normalized key" do
    path = String.duplicate("İ", 127) <> "/" <> String.duplicate("a", 255) <> "/x"
    assert byte_size(path) == 512

    assert {:ok, [%{path: ^path, normalized_path: key, content: ""}]} =
             SkillFiles.parse([%{"path" => path, "content" => ""}])

    assert byte_size(key) > 512
  end

  defp reject(paths) do
    files = Enum.map(paths, &%{path: &1, content: ""})
    assert {:error, :validation_error, %{files: [_]}} = SkillFiles.parse(files)
    assert {:error, :internal_server_error} = SkillFiles.validate_for_export(files)
  end
end
