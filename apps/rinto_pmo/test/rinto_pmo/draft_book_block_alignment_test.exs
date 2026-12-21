defmodule RintoPMO.DraftBookBlockAlignmentTest do
  use ExUnit.Case, async: true

  alias RintoPMO.Reviews.Content

  test "first fragment retains its identity across a split and merge between other blocks" do
    actor = UUIDv7.generate()
    lead = "# Leading\r\nIntro\r\n\r\n"
    first = "## A\r\nStarter\r\n\r\n"
    suffix = "Tail\r\n\r\n"
    last = "## B\r\nUnchanged\r\n"
    initial = prepare("Draft", lead <> first <> suffix <> last)
    divided = prepare("Draft", lead <> first <> "## " <> suffix <> last)

    before = Content.blocks(initial, nil, actor)
    [title, intro, a, b] = ids(before)
    split = Content.blocks(divided, before, actor)

    assert [^title, ^intro, ^a, new, ^b] = ids(split)
    refute new in ids(before)
    assert [^title, ^intro, ^a, ^b] = initial |> Content.blocks(split, actor) |> ids()
    assert Enum.map(split, & &1.content) == ["Draft" | divided.body]
    assert Enum.map(before, & &1.content) == ["Draft" | initial.body]
  end

  test "title-only changes retain unique body identities, never assign an ambiguous repeated section" do
    actor = UUIDv7.generate()
    source = "## A\nOne\n\n## B\nTwo\n"
    old = Content.blocks(prepare("Old", source), nil, actor)
    assert ids(old) == prepare("New", source) |> Content.blocks(old, actor) |> ids()

    # The duplicate sections have byte-identical Markdown, including separators.
    section = "## Duplicate\nRepeat\n\n"
    duplicate = prepare("Draft", section <> section <> "## Last\nUnique\n")
    ambiguous = Content.blocks(duplicate, nil, actor)
    assert [title, a, b, last] = ids(ambiguous)

    assert [^title, after_a, after_b, ^last] =
             duplicate |> Content.blocks(ambiguous, actor) |> ids()

    refute after_a in [a, b]
    refute after_b in [a, b, after_a]
  end

  defp prepare(title, text) do
    {:ok, source} = Content.prepare(title, text)
    source
  end

  defp ids(blocks), do: Enum.map(blocks, & &1.block_id)
end
