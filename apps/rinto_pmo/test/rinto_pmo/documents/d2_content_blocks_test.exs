defmodule RintoPMO.Documents.D2ContentBlocksTest do
  use ExUnit.Case, async: true

  alias RintoPMO.Documents.{ChunkWindows, ContentBlocks}

  test "keeps title separate and cuts Markdown without rendering any source" do
    body =
      "\r\n# 同名\r\n\r\n```md\r\n## not a section\r\n```\r\n\r\n## 表\r\n\r\n|甲|🙂|\r\n|--|--|\r\n|\\*|值|  \r\n"

    assert {:ok, %{title: "同名", body: [first, second]} = source} =
             ContentBlocks.source("同名", body)

    assert first =~ "## not a section"
    assert String.starts_with?(second, "## 表")
    assert first <> second == body

    assert {"同名", ^body} =
             source
             |> ContentBlocks.initialize(UUIDv7.generate())
             |> ContentBlocks.title_and_markdown()

    assert {:ok, %{title: "", body: ["# Real H1"]}} = ContentBlocks.source("", "# Real H1")
    assert {:error, :validation_error, _} = ContentBlocks.source(" \t", "\n ")
    assert {:error, :validation_error, _} = ContentBlocks.source("line\n2", "Body")
  end

  test "ordered client refs allow two insertions and a move, and cannot name supplied new IDs" do
    actor = UUIDv7.generate()
    [title, z, a] = ContentBlocks.initialize(%{title: "", body: ["Z", "A"]}, actor)

    ops = [
      %{
        "op" => "insert_after",
        "client_ref" => "x",
        "after_block_id" => a.block_id,
        "content" => "X"
      },
      %{"op" => "insert_after", "client_ref" => "y", "after_client_ref" => "x", "content" => "Y"},
      %{"op" => "move_after", "block_id" => z.block_id, "after_client_ref" => "y"}
    ]

    assert {:ok, [^title, ^a, x, y, ^z], %{"x" => xid, "y" => yid}} =
             ContentBlocks.edit([title, z, a], %{"block_ops" => ops}, actor)

    assert x.block_id == xid and y.block_id == yid and xid != yid
    assert x.content == "X" and y.content == "Y"

    [insert_x, insert_y, move] = ops

    for invalid <- [
          [insert_y, insert_x],
          [insert_x, %{insert_y | "client_ref" => "x"}],
          [Map.put(insert_x, "block_id", UUIDv7.generate())],
          [Map.put(insert_x, "after_client_ref", "x")],
          [insert_x, %{move | "after_client_ref" => "missing"}],
          [%{insert_x | "after_block_id" => UUIDv7.generate()}]
        ] do
      assert {:error, :validation_error, %{operation_index: _}} =
               ContentBlocks.edit([title, z, a], %{"block_ops" => invalid}, actor)
    end
  end

  test "windows preserve every byte of wide tables, code tails, Chinese and emoji" do
    body = "```text\n" <> String.duplicate("甲🙂", 48) <> "末行\n```\n|" <> String.duplicate("值|", 40)
    ranges = ChunkWindows.ranges(:body, body, 32)
    assert [{0, _} | _] = ranges
    assert elem(List.last(ranges), 1) == byte_size(body)

    parts =
      for {start, stop} <- ranges do
        assert (stop - start) in 1..32
        part = binary_part(body, start, stop - start)
        assert String.valid?(part)
        part
      end

    assert Enum.join(parts) == body
    assert ChunkWindows.ranges(:title, "") == []
    assert ChunkWindows.ranges(:title, "甲🙂") == [{0, 7}]
  end
end
