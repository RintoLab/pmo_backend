defmodule RintoPMO.Documents.PendingMerge do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Documents.{ContentBlocks, DocumentBlock, NativeDrafts, WorkingDiff}
  alias RintoPMO.References.Web

  def build(repo, plan, resolution, phase) do
    with {:ok, attrs, insert} <- operation(plan.head.blocks, plan.item, resolution),
         {:ok, identity} <- insertion_id(repo, plan, insert, phase),
         {:ok, entries, refs} <- ContentBlocks.edit(plan.head.blocks, attrs, plan.actor.id),
         {entries, refs} <- retain_identity(entries, refs, identity),
         body = NativeDrafts.draft_body(entries),
         :ok <- ensure_effect(plan, body) do
      {:ok, %{entries: entries, body: body, refs: refs, effect: effect(resolution, attrs)}}
    else
      {:error, code, details} -> {:error, {code, details}}
      error -> error
    end
  end

  defp operation(
         _blocks,
         %{"operation" => "title"},
         %{"operation" => "set_title", "title" => title} = op
       )
       when map_size(op) == 2 and is_binary(title),
       do: {:ok, %{"title" => title}, :none}

  defp operation([_title | body], item, resolution) do
    exists? = Enum.any?(body, &(&1.block_id == item["block_id"]))
    block_operation(item["operation"], exists?, item, resolution)
  end

  defp block_operation(
         "update",
         true,
         item,
         %{"operation" => "update_block", "content" => text} = op
       )
       when map_size(op) == 2 and is_binary(text),
       do:
         attrs(%{"op" => "update", "block_id" => item["block_id"], "content" => normalize(text)})

  defp block_operation("delete", true, item, %{"operation" => "delete_block"} = op)
       when map_size(op) == 1,
       do: attrs(%{"op" => "delete", "block_id" => item["block_id"]})

  defp block_operation(
         "move",
         true,
         item,
         %{"operation" => "move_block", "after_block_id" => anchor} = op
       )
       when map_size(op) == 2,
       do:
         attrs(%{
           "op" => "move_after",
           "block_id" => item["block_id"],
           "after_block_id" => anchor
         })

  defp block_operation(
         source,
         false,
         item,
         %{
           "operation" => "insert_block",
           "content" => text,
           "after_block_id" => anchor,
           "client_ref" => ref
         } = op
       )
       when source in ~w(insert update move) and map_size(op) == 4 and is_binary(text) and
              is_binary(ref) do
    attrs = %{
      "op" => "insert_after",
      "content" => normalize(text),
      "after_block_id" => anchor,
      "client_ref" => ref
    }

    id = if source == "insert", do: item["block_id"], else: :new
    {:ok, %{"block_ops" => [attrs]}, {ref, id}}
  end

  defp block_operation(_, _, _, _), do: invalid("does not resolve this pending operation")

  defp attrs(op), do: {:ok, %{"block_ops" => [op]}, :none}
  defp normalize(text), do: if(String.valid?(text), do: Web.normalize(text), else: text)

  defp insertion_id(_repo, _plan, :none, _phase), do: {:ok, nil}

  defp insertion_id(repo, plan, {ref, :new}, :preview),
    do: verified_id(repo, plan, ref, plan.item["id"])

  defp insertion_id(_repo, _plan, {_ref, :new}, :confirm), do: {:ok, nil}
  defp insertion_id(repo, plan, {ref, id}, _phase), do: verified_id(repo, plan, ref, id)

  defp verified_id(repo, plan, ref, id) do
    live =
      Enum.any?(plan.drafts, fn draft ->
        Enum.any?(draft.body["blocks"], &(&1["block_id"] == id)) or
          Enum.any?(
            draft.pending,
            &(&1["id"] != plan.item["id"] and &1["operation"] == "insert" and &1["block_id"] == id)
          )
      end)

    if live or repo.exists?(from b in DocumentBlock, where: b.block_id == ^id),
      do: invalid("cannot reuse the insertion identity"),
      else: {:ok, {ref, id}}
  end

  defp retain_identity(entries, refs, nil), do: {entries, refs}

  defp retain_identity(entries, refs, {ref, id}) do
    generated = Map.fetch!(refs, ref)
    blocks = Enum.map(entries, &if(&1.block_id == generated, do: %{&1 | block_id: id}, else: &1))
    {blocks, Map.put(refs, ref, id)}
  end

  defp ensure_effect(plan, body) do
    cond do
      String.trim(body["title"]) == "" and
          Enum.all?(body["blocks"], &(String.trim(&1["content"]) == "")) ->
        invalid("would leave both title and body blank")

      WorkingDiff.changes(plan.base, body) == [] ->
        invalid("does not change published content")

      true ->
        :ok
    end
  end

  defp effect(resolution, %{"block_ops" => [%{"content" => content}]}),
    do: Map.put(resolution, "content", content)

  defp effect(resolution, _), do: resolution
  defp invalid(message), do: {:error, {:validation_error, %{resolution: [message]}}}
end
