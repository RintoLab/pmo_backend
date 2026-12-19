defmodule RintoPMO.Cases.Projection do
  @moduledoc """
  Pure projections, UTF-8 grapheme-boundary truncation, and editable field
  diffing for Cases. Performs no database I/O.
  """

  alias RintoPMO.Cases.{Case, CaseEdit, Input}

  @summary_max_bytes 240
  @ellipsis "…"
  @ellipsis_bytes byte_size(@ellipsis)

  @spec summary_max_bytes() :: pos_integer()
  def summary_max_bytes, do: @summary_max_bytes

  @doc """
  Truncates `text` to at most `max_bytes` UTF-8 bytes on grapheme cluster
  boundaries. Appends `…` when truncated so total bytes remain `<= max_bytes`.
  """
  @spec truncate_utf8(String.t(), pos_integer()) :: {String.t(), boolean()}
  def truncate_utf8(text, max_bytes \\ @summary_max_bytes)
      when is_binary(text) and is_integer(max_bytes) and max_bytes >= @ellipsis_bytes do
    if byte_size(text) <= max_bytes do
      {text, false}
    else
      limit = max_bytes - @ellipsis_bytes
      prefix = take_graphemes_within(text, limit)
      {prefix <> @ellipsis, true}
    end
  end

  @spec summary(Case.t()) :: map()
  def summary(%Case{} = row) do
    {conditions, cond_trunc?} = truncate_utf8(row.conditions)
    {decision, dec_trunc?} = truncate_utf8(row.decision)
    {rationale, rat_trunc?} = truncate_utf8(row.rationale)

    truncated_fields =
      [
        if(cond_trunc?, do: "conditions"),
        if(dec_trunc?, do: "decision"),
        if(rat_trunc?, do: "rationale")
      ]
      |> Enum.reject(&is_nil/1)

    %{
      id: row.id,
      title: row.title,
      pending_delete: not is_nil(row.pending_delete_at),
      conditions: conditions,
      decision: decision,
      rationale: rationale,
      truncated_fields: truncated_fields
    }
  end

  @spec detail(Case.t(), CaseEdit.t() | nil, {[String.t()], boolean()}) :: map()
  def detail(%Case{} = row, last_edit, {label_ids, has_more_labels}) do
    %{
      id: row.id,
      title: row.title,
      conditions: row.conditions,
      options: row.options,
      decision: row.decision,
      rationale: row.rationale,
      decided_by: row.decided_by,
      sources: row.sources,
      seq: row.seq,
      created_at: row.created_at,
      created_by: row.created_by,
      channel: row.channel,
      pending_delete: pending_delete(row),
      last_edit: if(last_edit, do: edit(last_edit)),
      label_ids: label_ids,
      has_more_labels: has_more_labels
    }
  end

  @spec pending_delete(Case.t()) :: map() | nil
  def pending_delete(%Case{pending_delete_at: nil}), do: nil

  def pending_delete(%Case{} = row) do
    %{
      actor_id: row.pending_delete_actor_id,
      channel: row.pending_delete_channel,
      at: row.pending_delete_at
    }
  end

  @spec edit(CaseEdit.t()) :: map()
  def edit(%CaseEdit{} = row) do
    %{
      seq: row.seq,
      actor_id: row.actor_id,
      channel: row.channel,
      at: row.at,
      changed_fields: row.changed_fields,
      note: row.note
    }
  end

  @spec impact_case(Case.t()) :: map()
  def impact_case(%Case{} = row) do
    %{
      id: row.id,
      title: row.title,
      decision: row.decision,
      pending_delete: pending_delete(row),
      seq: row.seq
    }
  end

  @spec web_knowledge_peer(map(), String.t(), map() | nil) :: map()
  def web_knowledge_peer(link_row, target_kind, display_revision) do
    display_title =
      case display_revision do
        %{subject: subject} when is_binary(subject) and subject != "" -> subject
        _ -> nil
      end

    excerpt =
      case display_revision do
        %{statement: statement} when is_binary(statement) and statement != "" ->
          statement |> truncate_utf8() |> elem(0)

        _ ->
          nil
      end

    %{
      edge_id: link_row.edge_id,
      target_id: link_row.target_id,
      target_kind: target_kind,
      display_title: display_title,
      excerpt: excerpt,
      archived: not is_nil(link_row.archived_at),
      created_at: link_row.created_at
    }
  end

  @spec mcp_knowledge_link(map()) :: map()
  def mcp_knowledge_link(link_row) do
    %{
      edge_id: link_row.edge_id,
      target_id: link_row.target_id,
      created_at: link_row.created_at,
      archived: not is_nil(link_row.archived_at)
    }
  end

  @spec web_case_peer(map()) :: map()
  def web_case_peer(rel_row) do
    %{
      edge_id: rel_row.edge_id,
      target_id: rel_row.target_id,
      target_kind: "case",
      direction: rel_row.direction,
      kind: rel_row.kind,
      display_title: rel_row.peer_title,
      pending_delete: not is_nil(rel_row.peer_pending_delete_at),
      created_at: rel_row.created_at
    }
  end

  @spec mcp_case_link(map()) :: map()
  def mcp_case_link(rel_row) do
    %{
      edge_id: rel_row.edge_id,
      direction: rel_row.direction,
      kind: rel_row.kind,
      target_id: rel_row.target_id,
      created_at: rel_row.created_at,
      pending_delete: not is_nil(rel_row.peer_pending_delete_at)
    }
  end

  @spec changed_fields(map(), map()) :: [String.t()]
  def changed_fields(before_editable, after_editable) do
    before_canon = Input.canonical_editable_payload(before_editable)
    after_canon = Input.canonical_editable_payload(after_editable)

    Input.editable_keys()
    |> Enum.filter(fn key -> Map.get(before_canon, key) != Map.get(after_canon, key) end)
    |> Enum.sort()
  end

  defp take_graphemes_within(text, limit) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn grapheme, {acc, used} ->
      size = byte_size(grapheme)

      if used + size <= limit do
        {:cont, {[grapheme | acc], used + size}}
      else
        {:halt, {acc, used}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end
end
