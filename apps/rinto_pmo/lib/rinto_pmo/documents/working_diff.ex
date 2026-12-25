defmodule RintoPMO.Documents.WorkingDiff do
  @moduledoc "Net change calculation and replay over stable block IDs, without persistence."

  alias RintoPMO.Documents.BlockOps

  def body(%{blocks: [%{role: :title, content: title, actor_id: title_actor_id} | body_blocks]}) do
    %{
      "title" => title,
      "title_actor_id" => title_actor_id,
      "blocks" => Enum.map(body_blocks, &block_view/1)
    }
  end

  def body(revision) do
    %{"title" => revision.title, "blocks" => Enum.map(revision.blocks, &block_view/1)}
  end

  def block_view(block) do
    %{"block_id" => block.block_id, "actor_id" => block.actor_id, "content" => block.content}
  end

  def changes(%{"title" => before, "blocks" => old}, %{"title" => after_title, "blocks" => new}) do
    old_by_id = by_id(old)
    new_by_id = by_id(new)

    title = if before != after_title, do: [change("title", nil, before, after_title)], else: []

    content =
      Enum.flat_map(old, fn %{"block_id" => id, "content" => before} ->
        case new_by_id[id] do
          nil -> [change("delete", id, before, nil)]
          %{"content" => ^before} -> []
          %{"content" => after_text} -> [change("update", id, before, after_text)]
        end
      end)

    old_ids = ids(old)
    new_ids = ids(new)
    previous = Map.new(Enum.zip(old_ids, [nil | old_ids]))

    unchanged_order =
      old_ids
      |> List.myers_difference(new_ids)
      |> Keyword.get_values(:eq)
      |> List.flatten()
      |> MapSet.new()

    {positions, _anchors} =
      Enum.flat_map_reduce(new, [nil], fn %{"block_id" => id, "content" => text}, anchors ->
        cond do
          not Map.has_key?(old_by_id, id) ->
            insertion =
              change("insert", id, nil, text)
              |> position(nil, anchors)
              |> Map.put("gap_ordinal", length(anchors) - 1)

            {[insertion], [id | anchors]}

          MapSet.member?(unchanged_order, id) ->
            {[], [id]}

          true ->
            before = old_by_id[id]["content"]
            {[position(change("move", id, before, before), previous[id], anchors)], [id]}
        end
      end)

    title ++ content ++ positions
  end

  defp change(op, id, before, after_text),
    do: %{"operation" => op, "block_id" => id, "before" => before, "after" => after_text}

  # New blocks in the same run are optional anchors. The last entry is the
  # original gap; never fall back past that gap if the published base removed it.
  defp position(change, previous, anchors) do
    Map.merge(change, %{
      "before_after_block_id" => previous,
      "after_block_id" => hd(anchors),
      "anchors" => anchors
    })
  end

  def equivalent?(left, right) do
    case {left["operation"], right["operation"]} do
      {"insert", "insert"} ->
        gap(left) == gap(right) and left["gap_ordinal"] == right["gap_ordinal"] and
          left["after"] == right["after"]

      {"move", "move"} ->
        left["block_id"] == right["block_id"] and left["anchors"] == right["anchors"]

      _ ->
        left == right
    end
  end

  def conflict?(left, right),
    do: not equivalent?(left, right) and claims_same_content?(left, right)

  defp claims_same_content?(%{"operation" => "title"}, right), do: right["operation"] == "title"
  defp claims_same_content?(_left, %{"operation" => "title"}), do: false

  defp claims_same_content?(
         %{"operation" => "insert"} = left,
         %{"operation" => "insert"} = right
       ),
       do: gap(left) == gap(right) or left["block_id"] == right["block_id"]

  defp claims_same_content?(%{"block_id" => id, "operation" => a}, %{
         "block_id" => id,
         "operation" => b
       }),
       do: a == b or Enum.any?([a, b], &(&1 in ["delete", "insert"]))

  defp claims_same_content?(_left, _right), do: false

  def apply(body, %{"operation" => "title", "after" => title}, _actor),
    do: {:ok, %{body | "title" => title}}

  def apply(body, %{"operation" => op} = change, actor) do
    id = change["block_id"]
    blocks = body["blocks"]

    case op do
      "delete" ->
        {:ok, %{body | "blocks" => Enum.reject(blocks, &(&1["block_id"] == id))}}

      "update" ->
        apply_op(body, %{op: :update, block_id: id, actor_id: actor, content: change["after"]})

      op when op in ["insert", "move"] ->
        with {:ok, anchor} <- resolve_anchor(blocks, change["anchors"]) do
          place(body, op, change, actor, anchor)
        end
    end
  end

  defp place(body, "move", change, _actor, anchor),
    do: apply_op(body, %{op: :move_after, block_id: change["block_id"], after_block_id: anchor})

  defp place(body, "insert", change, actor, anchor) do
    apply_op(body, %{
      op: :insert_after,
      after_block_id: anchor,
      block_id: change["block_id"],
      actor_id: actor,
      content: change["after"]
    })
  end

  # A different actor may have placed an identical insertion under their own
  # block ID. Later changes in this run should still use it as their anchor.
  def translate_anchors(%{"anchors" => anchors} = change, aliases) do
    %{change | "anchors" => Enum.map(anchors, &Map.get(aliases, &1, &1))}
  end

  def translate_anchors(change, _aliases), do: change

  defp resolve_anchor(blocks, anchors) do
    present = MapSet.new(ids(blocks))

    case Enum.find(anchors, :missing, &(is_nil(&1) or MapSet.member?(present, &1))) do
      :missing -> {:error, :missing_anchor}
      id -> {:ok, id}
    end
  end

  def apply_ops(body, operations) do
    entries =
      Enum.map(body["blocks"], fn block ->
        %{block_id: block["block_id"], actor_id: block["actor_id"], content: block["content"]}
      end)

    with {:ok, blocks} <- BlockOps.apply(entries, operations) do
      {:ok, %{body | "blocks" => Enum.map(blocks, &block_view/1)}}
    end
  end

  defp apply_op(body, operation) do
    case apply_ops(body, [operation]) do
      {:ok, body} -> {:ok, body}
      {:error, :invalid_block_op, _} -> {:error, :missing_or_conflicting_block}
    end
  end

  defp gap(change), do: List.last(change["anchors"])
  defp ids(blocks), do: Enum.map(blocks, & &1["block_id"])
  defp by_id(blocks), do: Map.new(blocks, &{&1["block_id"], &1})
end
