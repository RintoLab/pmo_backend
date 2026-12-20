defmodule RintoPMO.Annotations.Anchor do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Documents.{DocumentRevision, WorkingCopies}

  def resolve(repo, document, attrs) do
    case {attrs["revision_id"], attrs["proposal_id"]} do
      {nil, nil} -> legacy(document, attrs)
      {id, nil} -> body(repo, document, id, attrs)
      {nil, id} -> change(repo, document, id, attrs)
      {_, _} -> invalid("Choose either a revision or a proposal")
    end
  end

  defp legacy(%{content_format: :blocks_v2}, _attrs),
    do: invalid("Choose the exact revision or proposal")

  defp legacy(_document, attrs) do
    if not is_nil(attrs["selection"]) or not is_nil(attrs["side"]),
      do: invalid("Choose a target for a selection or diff side"),
      else: {:ok, :legacy}
  end

  defp body(repo, document, id, attrs) do
    block_id = attrs["block_id"]

    with {:ok, id} <- UUIDv7.cast(id),
         %DocumentRevision{} = revision <-
           repo.get_by(DocumentRevision, document_id: document.id, id: id),
         {:ok, text} <- block_text(repo, revision, block_id),
         {:ok, selection, quote} <- selection(text, attrs["selection"], document.content_format) do
      if attrs["side"],
        do: invalid("A revision annotation has no diff side"),
        else:
          {:ok,
           %{
             revision_id: id,
             block_id: block_id,
             block_text: text,
             selection: selection,
             selected_text: quote
           }}
    else
      nil -> invalid("Revision does not belong to this document")
      :error -> invalid("Invalid revision ID")
      error -> error
    end
  end

  defp block_text(_repo, _revision, nil), do: {:ok, nil}

  defp block_text(repo, revision, id) do
    with {:ok, id} <- UUIDv7.cast(id),
         text when is_binary(text) <-
           repo.one(
             from b in Ecto.assoc(revision, :blocks), where: b.block_id == ^id, select: b.content
           ) do
      {:ok, text}
    else
      _ -> invalid("Block is not in the named revision")
    end
  end

  defp change(repo, document, id, attrs) do
    side = attrs["side"]

    with {:ok, snapshot} <- WorkingCopies.pin(repo, document, id),
         {:ok, text} <- side_text(snapshot.change, side),
         {:ok, selection, quote} <- selection(text, attrs["selection"], document.content_format) do
      {:ok,
       %{
         revision_id: snapshot.base_revision_id,
         change_snapshot_id: snapshot.id,
         block_id: snapshot.change["block_id"],
         block_text: text,
         selected_text: quote,
         side: side,
         selection: selection
       }}
    end
  end

  defp side_text(_change, nil), do: {:ok, nil}

  defp side_text(change, side) when side in ["before", "after"] do
    case change[side] do
      text when is_binary(text) -> {:ok, text}
      _ -> invalid("This diff side has no text")
    end
  end

  defp side_text(_change, _side), do: invalid("side must be before or after")

  defp selection(_text, nil, _format), do: {:ok, nil, nil}

  defp selection(_text, range, :blocks_v2) when is_map(range) and not is_map_key(range, "quote"),
    do: invalid("Selection requires the exact quoted text")

  defp selection(text, %{"start" => start, "end" => finish} = range, _format)
       when is_binary(text) and is_integer(start) and is_integer(finish) and
              start >= 0 and finish > start and finish <= byte_size(text) do
    quote = binary_part(text, start, finish - start)

    cond do
      not String.valid?(quote) ->
        invalid("Selection must end and start at UTF-8 character boundaries")

      Map.get(range, "quote", quote) != quote ->
        invalid("Selection does not match the quoted text")

      true ->
        {:ok, %{"start" => start, "end" => finish}, quote}
    end
  end

  defp selection(_text, _range, _format),
    do: invalid("Selection must be a nonempty UTF-8 byte range within the target")

  defp invalid(reason), do: {:error, {:validation_error, %{anchor: [reason]}}}
end
