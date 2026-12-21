defmodule RintoPMO.Documents.NativeSelection do
  @moduledoc false

  alias RintoPMO.Documents.WorkingDiff

  def plan(base, selected, drafts) do
    ordered = Enum.sort_by(selected, &position_change?(&1.change))

    with :ok <- check_compatibility(ordered),
         :ok <- check_position_dependencies(ordered, drafts),
         {:ok, published} <- apply_selected(base, ordered),
         :ok <- check_order(published, ordered),
         :ok <- check_content(published),
         :ok <- require_effect(base, published) do
      {:ok, published, ordered, Enum.map(drafts, &rebase(&1, published, ordered))}
    end
  end

  defp position_change?(change), do: change["operation"] in ["insert", "move"]

  defp check_compatibility(selected) do
    conflict =
      Enum.find_value(selected, fn a ->
        Enum.find_value(selected, fn b ->
          if a.id < b.id and a.actor_id != b.actor_id and conflicting?(a.change, b.change),
            do: [a.id, b.id]
        end)
      end)

    if conflict,
      do: invalid(:proposal_ids, "selected proposals conflict", %{conflict: conflict}),
      else: :ok
  end

  @doc false
  def conflicting?(a, b) do
    cond do
      position_change?(a) and position_change?(b) ->
        a["after_block_id"] == b["after_block_id"] or WorkingDiff.conflict?(a, b)

      a == b ->
        true

      true ->
        WorkingDiff.conflict?(a, b)
    end
  end

  # The predecessor can already exist at the head and still have an unselected
  # move in this very draft. Landing its dependent first would strand it when
  # rebase replays the predecessor's move without the now-published dependent.
  defp check_position_dependencies(selected, drafts) do
    positions = Enum.filter(selected, &position_change?(&1.change))
    chosen = MapSet.new(positions, &{&1.source_copy_id, &1.change["block_id"]})

    unselected =
      for draft <- drafts,
          change <- draft.changes,
          position_change?(change),
          key = {draft.copy.id, change["block_id"]},
          not MapSet.member?(chosen, key),
          into: MapSet.new(),
          do: key

    case Enum.find(
           positions,
           &MapSet.member?(unselected, {&1.source_copy_id, &1.change["after_block_id"]})
         ) do
      nil ->
        :ok

      proposal ->
        invalid(:proposal_ids, "select the predecessor's position change first or together", %{
          proposal_id: proposal.id,
          predecessor_block_id: proposal.change["after_block_id"]
        })
    end
  end

  defp apply_selected(base, ordered) do
    Enum.reduce_while(ordered, {:ok, base}, fn proposal, {:ok, body} ->
      case apply_change(body, proposal.change, proposal.actor_id) do
        {:ok, body} ->
          {:cont, {:ok, body}}

        {:error, reason} ->
          {:halt,
           invalid(:proposal_ids, "selected proposal has an unresolved dependency", %{
             proposal_id: proposal.id,
             reason: reason
           })}
      end
    end)
  end

  defp check_order(body, selected) do
    ids = Enum.map(body["blocks"], & &1["block_id"])
    predecessors = Map.new(Enum.zip(ids, [nil | ids]))

    case Enum.find(selected, &invalid_order?(&1.change, predecessors)) do
      nil ->
        :ok

      proposal ->
        invalid(:proposal_ids, "selected moves have incompatible order", %{
          proposal_id: proposal.id
        })
    end
  end

  defp invalid_order?(%{"after_block_id" => anchor, "block_id" => id}, predecessors),
    do: Map.fetch(predecessors, id) != {:ok, anchor}

  defp invalid_order?(_change, _positions), do: false

  defp check_content(%{"title" => title, "blocks" => blocks}) do
    if String.trim(title) == "" and Enum.all?(blocks, &(String.trim(&1["content"]) == "")),
      do: invalid(:proposal_ids, "selection would leave both title and body blank"),
      else: :ok
  end

  defp require_effect(base, published) do
    if WorkingDiff.changes(base, published) == [],
      do: invalid(:proposal_ids, "selection does not change published content"),
      else: :ok
  end

  def rebase_after_merge(base, published, drafts) do
    effects = Enum.map(WorkingDiff.changes(base, published), &%{change: &1, source_copy_id: nil})
    Enum.map(drafts, &rebase(&1, published, effects, :merge))
  end

  defp rebase(draft, published, selected, mode \\ :selection) do
    {body, newly_pending} =
      Enum.reduce(draft.changes, {published, []}, &rebase_one(&1, &2, draft.copy, selected, mode))

    %{draft | body: body, changes: WorkingDiff.changes(published, body)}
    |> Map.put(:new_pending, Enum.reverse(newly_pending))
  end

  defp rebase_one(change, {body, pending}, copy, selected, mode) do
    with :ok <- retain_predecessor(change, pending, mode),
         {:ok, body} <- remaining_change(change, body, copy, selected) do
      {body, pending}
    else
      {:error, reason} -> {body, [pending_item(change, copy, reason) | pending]}
    end
  end

  # A predecessor whose new position just became pending in this draft cannot
  # be treated as if it had safely moved to the draft's intended location.
  defp retain_predecessor(%{"after_block_id" => id}, pending, :merge) when not is_nil(id) do
    if Enum.any?(pending, &(&1["block_id"] == id and position_change?(&1))),
      do: {:error, :conflicting_publication},
      else: :ok
  end

  defp retain_predecessor(_change, _pending, _mode), do: :ok

  defp remaining_change(change, body, copy, selected) do
    cond do
      landed?(change, selected) ->
        {:ok, body}

      Enum.any?(selected, &(&1.source_copy_id != copy.id and conflicting?(change, &1.change))) ->
        {:error, :conflicting_publication}

      true ->
        # A selected dependency of this copy is now part of the real base.
        # Replay against the exact predecessor; do not treat it as a rival draft.
        apply_change(body, change, copy.actor_id)
    end
  end

  # Textually identical new insertions under distinct IDs are not the same
  # effect: otherwise a draft and its links silently lose the original ID.
  defp landed?(change, selected), do: Enum.any?(selected, &(&1.change == change))

  defp pending_item(change, copy, reason) do
    Map.merge(change, %{
      "base_revision_id" => copy.base_revision_id,
      "actor_id" => copy.actor_id,
      "source_copy_id" => copy.id,
      "source_copy_version" => copy.version,
      "reason" => Atom.to_string(reason)
    })
  end

  defp apply_change(body, %{"operation" => "title", "after" => title} = change, actor) do
    if body["title"] == change["before"],
      do: {:ok, %{body | "title" => title, "title_actor_id" => actor}},
      else: {:error, :content_changed}
  end

  defp apply_change(
         body,
         %{"operation" => op, "block_id" => id, "before" => before} = change,
         actor
       )
       when op in ["update", "delete"] do
    case Enum.find(body["blocks"], &(&1["block_id"] == id)) do
      %{"content" => ^before} -> WorkingDiff.apply(body, change, actor)
      nil -> {:error, :missing_block}
      _ -> {:error, :content_changed}
    end
  end

  defp apply_change(body, %{"after_block_id" => anchor} = change, actor) do
    # D2 selection is not the legacy fallback-to-an-earlier-gap behavior.
    # The actual predecessor must exist or be selected earlier in this plan.
    WorkingDiff.apply(body, Map.put(change, "anchors", [anchor]), actor)
  end

  defp invalid(field, message, extra \\ %{}),
    do: {:error, {:validation_error, Map.put(extra, field, [message])}}
end
