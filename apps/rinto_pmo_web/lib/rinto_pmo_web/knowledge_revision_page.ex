defmodule RintoPMOWeb.KnowledgeRevisionPage do
  @moduledoc false

  alias RintoPMO.Actors
  alias RintoPMO.Cases.Snapshot
  alias RintoPMO.Knowledge.{CaseDetails, RevisionReads}
  alias RintoPMOWeb.{DraftBookContentPage, Endpoint}

  @salt "knowledge-revisions:v1"
  @max_inline_bytes 24_576

  def history(scope, type, id, args) do
    include_content_ref = match?({:rest, _}, scope)

    with {:ok, record} <- RevisionReads.record(type, id),
         binding = {scope, type, record.id, :history},
         stamp = RevisionReads.fingerprint(record),
         {:ok, position} <- decode(args[:cursor], binding, stamp, nil),
         {:ok, result, next} <-
           RevisionReads.directory(
             record,
             args
             |> Map.put(:after, position)
             |> Map.put(:include_content_ref, include_content_ref)
           ),
         :ok <- RevisionReads.unchanged(record) do
      {:ok, Map.put(result, :next_cursor, encode(binding, stamp, next))}
    end
  end

  def exact({:rest, {:web, actor_id, _generation}}, type, id, rid, %{include_cases: true}) do
    Snapshot.read(fn ->
      with {:ok, record} <- RevisionReads.record(type, id),
           {:ok, header, snapshot} <- RevisionReads.exact(record, rid, include_content_ref: true),
           actor = Actors.get_actor!(actor_id),
           {:ok, cases} <- CaseDetails.web_revision_cases(actor, record),
           :ok <- RevisionReads.unchanged(record) do
        {:ok,
         header
         |> RevisionReads.wire_content(snapshot)
         |> Map.merge(%{
           current_revision_id: record.current_revision_id,
           pending_revision_id: record.pending_revision_id,
           reviewable: header.classification == "current_pending",
           cases: cases
         })}
      end
    end)
  end

  def exact(_scope, _type, _id, _rid, %{include_cases: true}), do: {:error, :bad_request}

  def exact(scope, type, id, rid, selectors) do
    include_content_ref = match?({:rest, _}, scope)

    with {:ok, record} <- RevisionReads.record(type, id),
         {:ok, header, snapshot} <-
           RevisionReads.exact(record, rid, include_content_ref: include_content_ref),
         binding = {scope, type, record.id, header.revision_id, :content},
         {:ok, value} <- exact_view(header, snapshot, record, selectors, binding),
         :ok <- RevisionReads.unchanged(record) do
      {:ok, value}
    end
  end

  defp exact_view(header, snapshot, _record, %{page: nil}, _binding), do: inline(header, snapshot)

  defp exact_view(header, snapshot, _record, selectors, _binding) when map_size(selectors) == 0,
    do: inline(header, snapshot)

  defp exact_view(%{content_source: :legacy}, _, _, %{page: "content"}, _),
    do: {:error, :legacy_content_not_connected}

  defp exact_view(header, snapshot, record, %{page: "content"} = selectors, binding) do
    stamp = RevisionReads.fingerprint(record)

    with {:ok, position} <- decode(selectors[:cursor], binding, stamp, {0, 0}) do
      parts = Enum.map(snapshot.blocks, &{&1.role, &1.content, &1.block_id})
      {fragments, next} = DraftBookContentPage.fragment_parts(parts, position)
      {:ok, Map.merge(header, %{fragments: fragments, next_cursor: encode(binding, stamp, next)})}
    end
  end

  defp inline(header, snapshot) do
    result = RevisionReads.wire_content(header, snapshot)

    if header.content_source == :legacy or byte_size(JSON.encode!(result)) <= @max_inline_bytes do
      {:ok, result}
    else
      {:error, :knowledge_result_too_large, %{page: "content"}}
    end
  end

  defp decode(nil, _, _, start), do: {:ok, start}

  defp decode(token, binding, stamp, _start) do
    case Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: 300) do
      {:ok, {^binding, ^stamp, position}} -> {:ok, position}
      {:ok, {^binding, _, _}} -> {:error, :knowledge_read_changed}
      _ -> {:error, :bad_request}
    end
  end

  defp encode(_, _, nil), do: nil

  defp encode(binding, stamp, next),
    do: Phoenix.Token.encrypt(Endpoint, @salt, {binding, stamp, next})
end
