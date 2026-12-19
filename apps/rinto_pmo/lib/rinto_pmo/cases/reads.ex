defmodule RintoPMO.Cases.Reads do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Cases.{
    Case,
    CaseEdit,
    CaseKnowledgeLink,
    CaseLabel,
    CaseRelation,
    Input,
    Projection
  }

  alias RintoPMO.Knowledge.{Fact, FactRevision, Label, Labels}

  @detail_label_preview_limit 20

  @spec list(map(), keyword()) :: {:ok, map()} | {:error, atom(), map()}
  def list(params, opts \\ []) do
    with {:ok, filters} <- Input.parse_list_filters(params, :list, opts),
         {:ok, page} <- list_entries(filters, :list) do
      {:ok, format_page(page)}
    end
  end

  @spec search(map(), keyword()) :: {:ok, map()} | {:error, atom(), map()}
  def search(params, opts \\ []) do
    with {:ok, filters} <- Input.parse_list_filters(params, :search, opts),
         {:ok, page} <- list_entries(filters, :search) do
      {:ok, format_page(page)}
    end
  end

  @doc false
  def list_entries(filters, mode) do
    fingerprint =
      {:cases, mode, filters.q, filters.pending_delete, filters.label_ids, filters.label_match}

    with {:ok, cursor} <- decode_time_id_cursor(filters.cursor, fingerprint) do
      rows =
        Case
        |> apply_pending_delete_filter(filters.pending_delete)
        |> apply_label_filter(filters.label_ids, filters.label_match)
        |> apply_search_filter(filters.q)
        |> apply_time_id_cursor(cursor)
        |> order_by([c], desc: c.created_at, desc: c.id)
        |> limit(^(filters.limit + 1))
        |> Repo.all()

      {:ok,
       build_page_entries(rows, filters.limit, fingerprint, fn row ->
         {Projection.summary(row), %{"t" => DateTime.to_iso8601(row.created_at), "id" => row.id}}
       end)}
    end
  end

  @spec show(String.t()) ::
          {:ok, map()} | {:error, :not_found} | {:error, :validation_error, map()}
  def show(id) do
    with {:ok, id} <- Input.parse_uuid(id, "id") do
      case Repo.get(Case, id) do
        nil ->
          {:error, :not_found}

        %Case{} = row ->
          {:ok, load_case_detail(row)}
      end
    end
  end

  defp load_case_detail(%Case{id: id} = row) do
    last_edit =
      Repo.one(
        from e in CaseEdit,
          where: e.case_id == ^id,
          order_by: [desc: e.seq],
          limit: 1
      )

    label_rows =
      Repo.all(
        from cl in CaseLabel,
          where: cl.case_id == ^id,
          order_by: [asc: cl.label_id],
          limit: ^(@detail_label_preview_limit + 1),
          select: cl.label_id
      )

    {label_ids, has_more} = split_preview_labels(label_rows)
    Projection.detail(row, last_edit, {label_ids, has_more})
  end

  defp split_preview_labels(rows) when length(rows) > @detail_label_preview_limit,
    do: {Enum.take(rows, @detail_label_preview_limit), true}

  defp split_preview_labels(rows), do: {rows, false}

  @spec list_edits(String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, :not_found} | {:error, :validation_error, map()}
  def list_edits(id, params \\ %{}, opts \\ []) do
    with {:ok, page} <- list_edits_entries(id, params, opts) do
      {:ok, format_page(page)}
    end
  end

  @doc false
  def list_edits_entries(id, params \\ %{}, opts \\ []) do
    with {:ok, id} <- Input.parse_uuid(id, "id"),
         {:ok, %{cursor: cursor_str, limit: limit}} <- Input.parse_pagination(params, opts),
         fingerprint = {:case_edits, id},
         {:ok, cursor} <- decode_seq_cursor(cursor_str, fingerprint),
         :ok <- ensure_case_exists(id) do
      {:ok, fetch_edits_page(id, cursor, limit, fingerprint)}
    end
  end

  defp fetch_edits_page(id, cursor, limit, fingerprint) do
    rows =
      CaseEdit
      |> where([e], e.case_id == ^id)
      |> apply_seq_cursor(cursor)
      |> order_by([e], desc: e.seq)
      |> limit(^(limit + 1))
      |> Repo.all()

    build_page_entries(rows, limit, fingerprint, fn row ->
      {Projection.edit(row), %{"seq" => row.seq}}
    end)
  end

  defp apply_seq_cursor(query, nil), do: query
  defp apply_seq_cursor(query, %{seq: seq}), do: where(query, [e], e.seq < ^seq)

  @doc "Paginated direct labels ordered by label_id ASC (used by MCP case-show section=labels)."
  def list_labels_entries(id, params \\ %{}, opts \\ []) do
    with {:ok, id} <- Input.parse_uuid(id, "id"),
         {:ok, %{cursor: cursor_str, limit: limit}} <- Input.parse_pagination(params, opts),
         fingerprint = {:case_labels, id},
         {:ok, cursor} <- decode_id_cursor(cursor_str, fingerprint),
         :ok <- ensure_case_exists(id) do
      {:ok, fetch_labels_page(id, cursor, limit, fingerprint)}
    end
  end

  defp fetch_labels_page(id, cursor, limit, fingerprint) do
    rows =
      from(l in Label,
        join: cl in CaseLabel,
        on: cl.label_id == l.id,
        where: cl.case_id == ^id,
        order_by: [asc: l.id],
        limit: ^(limit + 1)
      )
      |> apply_id_cursor(cursor)
      |> Repo.all()

    build_page_entries(rows, limit, fingerprint, fn row ->
      {Label.view(row), %{"id" => row.id}}
    end)
  end

  defp apply_id_cursor(query, nil), do: query
  defp apply_id_cursor(query, %{id: after_id}), do: where(query, [l], l.id > ^after_id)

  defp ensure_case_exists(id) do
    if Repo.exists?(from c in Case, where: c.id == ^id), do: :ok, else: {:error, :not_found}
  end

  @spec list_for_knowledge(:fact | :habit, String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, :not_found} | {:error, :validation_error, map()}
  def list_for_knowledge(type, knowledge_id, params \\ %{}, opts \\ [])
      when type in [:fact, :habit] do
    with {:ok, page} <- list_for_knowledge_entries(type, knowledge_id, params, opts) do
      {:ok, format_page(page)}
    end
  end

  @doc false
  def list_for_knowledge_entries(type, knowledge_id, params \\ %{}, opts \\ [])
      when type in [:fact, :habit] do
    surface = Keyword.get(opts, :surface, :web)
    include_revisions? = Keyword.get(opts, :include_revisions, false)
    skip_visibility? = Keyword.get(opts, :skip_visibility_check, false)

    with {:ok, knowledge_id} <- Input.parse_uuid(knowledge_id, "id"),
         {:ok, %{cursor: cursor_str, limit: limit}} <- Input.parse_pagination(params, opts),
         fingerprint = {:case_context, type, knowledge_id},
         {:ok, cursor} <- decode_time_id_cursor(cursor_str, fingerprint),
         :ok <-
           ensure_knowledge_visible(
             type,
             knowledge_id,
             surface,
             include_revisions?,
             skip_visibility?
           ) do
      query =
        from l in CaseKnowledgeLink,
          join: c in Case,
          on: c.id == l.case_id,
          where: l.knowledge_id == ^knowledge_id,
          order_by: [desc: l.created_at, desc: l.id],
          limit: ^(limit + 1),
          select: {l.created_at, l.id, c}

      query =
        case cursor do
          nil ->
            query

          %{t: t, id: cid} ->
            where(query, [l], l.created_at < ^t or (l.created_at == ^t and l.id < ^cid))
        end

      rows = Repo.all(query)

      {:ok,
       build_page_entries(rows, limit, fingerprint, fn {created_at, edge_id, case_row} ->
         {Projection.summary(case_row),
          %{"t" => DateTime.to_iso8601(created_at), "id" => edge_id}}
       end)}
    end
  end

  @spec list_links(String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, :not_found} | {:error, :validation_error, map()}
  def list_links(id, target_kind, params \\ %{}, opts \\ []) do
    with {:ok, page} <- list_links_entries(id, target_kind, params, opts) do
      {:ok, format_page(page)}
    end
  end

  @doc false
  def list_links_entries(id, target_kind, params \\ %{}, opts \\ []) do
    surface = Keyword.get(opts, :surface, :web)

    with {:ok, id} <- Input.parse_uuid(id, "id"),
         {:ok, target_kind} <- Input.parse_target_kind(target_kind),
         {:ok, %{cursor: cursor_str, limit: limit}} <- Input.parse_pagination(params, opts),
         fingerprint = {:case_links, id, target_kind},
         {:ok, cursor} <- decode_time_id_cursor(cursor_str, fingerprint) do
      if Repo.exists?(from c in Case, where: c.id == ^id) do
        {:ok, query_links_page(id, target_kind, cursor, limit, fingerprint, surface)}
      else
        {:error, :not_found}
      end
    end
  end

  @spec deletion_impact(String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found} | {:error, :validation_error, map()}
  def deletion_impact(id, opts \\ []) do
    peer_limit = Keyword.get(opts, :limit, 20)

    with {:ok, id} <- Input.parse_uuid(id, "id") do
      repeatable_read_snapshot(fn -> load_deletion_impact(id, peer_limit) end)
    end
  end

  defp load_deletion_impact(id, peer_limit) do
    case Repo.get(Case, id) do
      nil ->
        {:error, :not_found}

      %Case{} = row ->
        counts = impact_counts(id)

        peers = %{
          facts: impact_group_page(id, "facts", row.seq, nil, peer_limit),
          habits: impact_group_page(id, "habits", row.seq, nil, peer_limit),
          outbound_cases: impact_group_page(id, "outbound_cases", row.seq, nil, peer_limit),
          inbound_cases: impact_group_page(id, "inbound_cases", row.seq, nil, peer_limit)
        }

        {:ok, %{case: Projection.impact_case(row), counts: counts, peers: peers}}
    end
  end

  @spec deletion_impact_page(String.t(), map(), keyword()) ::
          {:ok, map()}
          | {:error, :not_found | :case_seq_conflict}
          | {:error, :validation_error, map()}
  def deletion_impact_page(id, params, opts \\ []) do
    with {:ok, id} <- Input.parse_uuid(id, "id"),
         {:ok, group} <- Input.parse_impact_group(Map.get(params, "group")),
         {:ok, expected_seq} <- Input.parse_expected_seq(Map.get(params, "expected_seq")),
         {:ok, %{cursor: cursor_str, limit: limit}} <-
           Input.parse_pagination(
             params,
             Keyword.put(opts, :extra_allowed, ~w(group expected_seq))
           ),
         fingerprint = {:deletion_impact, id, group, expected_seq},
         {:ok, cursor} <- decode_time_id_cursor(cursor_str, fingerprint) do
      repeatable_read_snapshot(fn ->
        load_deletion_impact_page(id, group, expected_seq, cursor, limit)
      end)
    end
  end

  defp load_deletion_impact_page(id, group, expected_seq, cursor, limit) do
    case Repo.one(from c in Case, where: c.id == ^id, select: c.seq) do
      nil ->
        {:error, :not_found}

      ^expected_seq ->
        page = impact_group_page(id, group, expected_seq, cursor, limit)
        {:ok, Map.merge(%{seq: expected_seq, group: group}, page)}

      _other_seq ->
        {:error, :case_seq_conflict}
    end
  end

  defp repeatable_read_snapshot(fun) do
    run_snapshot_transaction(fun, true)
  rescue
    e in Postgrex.Error ->
      if e.postgres.code == :active_sql_transaction and
           Repo.config()[:pool] == Ecto.Adapters.SQL.Sandbox do
        run_snapshot_transaction(fun, false)
      else
        reraise e, __STACKTRACE__
      end
  end

  defp run_snapshot_transaction(fun, set_isolation?) do
    Repo.transact(fn ->
      if set_isolation? do
        Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
      end

      fun.()
    end)
  end

  @spec format_page(%{entries: [{map(), map()}], has_more: boolean(), query_fingerprint: term()}) ::
          map()
  def format_page(%{entries: entries, has_more: has_more, query_fingerprint: fingerprint}) do
    items = Enum.map(entries, &elem(&1, 0))

    next_cursor =
      if has_more and entries != [] do
        {_item, sort_keys} = List.last(entries)
        Input.encode_cursor(fingerprint, sort_keys)
      else
        nil
      end

    %{items: items, next_cursor: next_cursor}
  end

  # -- Visibility checks --

  defp ensure_knowledge_visible(_type, _id, _surface, _include_revisions?, true), do: :ok

  defp ensure_knowledge_visible(type, id, :web, _include_revisions?, false) do
    if Repo.exists?(from f in Fact.of_type(type), where: f.id == ^id),
      do: :ok,
      else: {:error, :not_found}
  end

  defp ensure_knowledge_visible(type, id, :mcp, false, false) do
    visible? =
      Repo.exists?(
        from f in Fact.of_type(type),
          where: f.id == ^id and not is_nil(f.current_revision_id) and is_nil(f.archived_at)
      )

    if visible?, do: :ok, else: {:error, :not_found}
  end

  defp ensure_knowledge_visible(type, id, :mcp, true, false) do
    visible? =
      Repo.exists?(
        from f in Fact.of_type(type),
          join: r in FactRevision,
          on: r.fact_id == f.id,
          where: f.id == ^id
      )

    if visible?, do: :ok, else: {:error, :not_found}
  end

  # -- Links & impact queries --

  defp query_links_page(id, target_kind, cursor, limit, fingerprint, surface)
       when target_kind in ["fact", "habit"] do
    type = String.to_existing_atom(target_kind)

    query =
      from l in CaseKnowledgeLink,
        join: f in Fact,
        on: f.id == l.knowledge_id and f.type == ^type,
        where: l.case_id == ^id,
        order_by: [desc: l.created_at, desc: l.id],
        limit: ^(limit + 1),
        select: %{
          edge_id: l.id,
          target_id: f.id,
          archived_at: f.archived_at,
          current_revision_id: f.current_revision_id,
          pending_revision_id: f.pending_revision_id,
          created_at: l.created_at
        }

    query =
      case cursor do
        nil ->
          query

        %{t: t, id: cid} ->
          where(query, [l], l.created_at < ^t or (l.created_at == ^t and l.id < ^cid))
      end

    rows = Repo.all(query)
    {page_rows, has_more} = split_page(rows, limit)

    revisions_by_fact =
      if surface == :web do
        batch_display_revisions(page_rows)
      else
        %{}
      end

    entries =
      Enum.map(page_rows, fn row ->
        item =
          if surface == :web do
            Projection.web_knowledge_peer(
              row,
              target_kind,
              Map.get(revisions_by_fact, row.target_id)
            )
          else
            Projection.mcp_knowledge_link(row)
          end

        {item, %{"t" => DateTime.to_iso8601(row.created_at), "id" => row.edge_id}}
      end)

    %{entries: entries, has_more: has_more, query_fingerprint: fingerprint}
  end

  defp query_links_page(id, "case", cursor, limit, fingerprint, surface) do
    query =
      from r in CaseRelation,
        join: peer in Case,
        on:
          peer.id ==
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE ? END",
              r.from_case_id,
              type(^id, UUIDv7),
              r.to_case_id,
              r.from_case_id
            ),
        where: r.from_case_id == ^id or r.to_case_id == ^id,
        order_by: [desc: r.created_at, desc: r.id],
        limit: ^(limit + 1),
        select: %{
          edge_id: r.id,
          from_case_id: r.from_case_id,
          target_id: peer.id,
          kind: r.kind,
          peer_title: peer.title,
          peer_pending_delete_at: peer.pending_delete_at,
          created_at: r.created_at
        }

    query =
      case cursor do
        nil ->
          query

        %{t: t, id: cid} ->
          where(query, [r], r.created_at < ^t or (r.created_at == ^t and r.id < ^cid))
      end

    rows = Repo.all(query)
    {page_rows, has_more} = split_page(rows, limit)

    entries =
      Enum.map(page_rows, fn row ->
        direction = if row.from_case_id == id, do: "outbound", else: "inbound"
        row = Map.put(row, :direction, direction)

        item =
          if surface == :web do
            Projection.web_case_peer(row)
          else
            Projection.mcp_case_link(row)
          end

        {item, %{"t" => DateTime.to_iso8601(row.created_at), "id" => row.edge_id}}
      end)

    %{entries: entries, has_more: has_more, query_fingerprint: fingerprint}
  end

  defp impact_counts(id) do
    knowledge_counts =
      from(l in CaseKnowledgeLink,
        join: f in Fact,
        on: f.id == l.knowledge_id,
        where: l.case_id == ^id,
        group_by: f.type,
        select: {f.type, count(l.id)}
      )
      |> Repo.all()
      |> Map.new()

    outbound_cases =
      Repo.one(from r in CaseRelation, where: r.from_case_id == ^id, select: count(r.id))

    inbound_cases =
      Repo.one(from r in CaseRelation, where: r.to_case_id == ^id, select: count(r.id))

    labels =
      Repo.one(from cl in CaseLabel, where: cl.case_id == ^id, select: count(cl.label_id))

    %{
      facts: Map.get(knowledge_counts, :fact, 0),
      habits: Map.get(knowledge_counts, :habit, 0),
      outbound_cases: outbound_cases,
      inbound_cases: inbound_cases,
      labels: labels
    }
  end

  defp impact_group_page(id, group, seq, cursor, limit) when group in ["facts", "habits"] do
    target_kind = if group == "facts", do: "fact", else: "habit"
    fingerprint = {:deletion_impact, id, group, seq}
    query_links_page(id, target_kind, cursor, limit, fingerprint, :web) |> format_page()
  end

  defp impact_group_page(id, group, seq, cursor, limit)
       when group in ["outbound_cases", "inbound_cases"] do
    fingerprint = {:deletion_impact, id, group, seq}

    query =
      case group do
        "outbound_cases" ->
          from r in CaseRelation,
            join: peer in Case,
            on: peer.id == r.to_case_id,
            where: r.from_case_id == ^id,
            order_by: [desc: r.created_at, desc: r.id],
            limit: ^(limit + 1),
            select: %{
              edge_id: r.id,
              target_id: peer.id,
              kind: r.kind,
              peer_title: peer.title,
              peer_pending_delete_at: peer.pending_delete_at,
              created_at: r.created_at
            }

        "inbound_cases" ->
          from r in CaseRelation,
            join: peer in Case,
            on: peer.id == r.from_case_id,
            where: r.to_case_id == ^id,
            order_by: [desc: r.created_at, desc: r.id],
            limit: ^(limit + 1),
            select: %{
              edge_id: r.id,
              target_id: peer.id,
              kind: r.kind,
              peer_title: peer.title,
              peer_pending_delete_at: peer.pending_delete_at,
              created_at: r.created_at
            }
      end

    query =
      case cursor do
        nil ->
          query

        %{t: t, id: cid} ->
          where(query, [r], r.created_at < ^t or (r.created_at == ^t and r.id < ^cid))
      end

    direction = if group == "outbound_cases", do: "outbound", else: "inbound"
    rows = Repo.all(query)

    build_page_entries(rows, limit, fingerprint, fn row ->
      item = Projection.web_case_peer(Map.put(row, :direction, direction))
      {item, %{"t" => DateTime.to_iso8601(row.created_at), "id" => row.edge_id}}
    end)
    |> format_page()
  end

  defp batch_display_revisions([]), do: %{}

  defp batch_display_revisions(rows) do
    preferred_ids =
      rows
      |> Enum.map(fn r -> r.current_revision_id || r.pending_revision_id end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    preferred_by_fact =
      if preferred_ids == [] do
        %{}
      else
        from(r in FactRevision,
          where: r.id in ^preferred_ids,
          select: {r.fact_id, %{subject: r.subject, statement: r.statement}}
        )
        |> Repo.all()
        |> Map.new()
      end

    missing_fact_ids =
      rows
      |> Enum.map(& &1.target_id)
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(preferred_by_fact, &1))

    fallback_by_fact =
      if missing_fact_ids == [] do
        %{}
      else
        from(r in FactRevision,
          where: r.fact_id in ^missing_fact_ids,
          distinct: r.fact_id,
          order_by: [asc: r.fact_id, desc: r.id],
          select: {r.fact_id, %{subject: r.subject, statement: r.statement}}
        )
        |> Repo.all()
        |> Map.new()
      end

    Map.merge(fallback_by_fact, preferred_by_fact)
  end

  # -- Filter & cursor helpers --

  defp apply_pending_delete_filter(query, nil), do: query

  defp apply_pending_delete_filter(query, true),
    do: where(query, [c], not is_nil(c.pending_delete_at))

  defp apply_pending_delete_filter(query, false),
    do: where(query, [c], is_nil(c.pending_delete_at))

  defp apply_label_filter(query, nil, _mode), do: query

  defp apply_label_filter(query, ids, mode) when is_list(ids) and ids != [] do
    Labels.filter_records(query, :case, %{label_ids: ids, label_match: mode})
  end

  defp apply_search_filter(query, nil), do: query

  defp apply_search_filter(query, q) do
    pattern = "%" <> Input.escape_like(q) <> "%"

    where(
      query,
      [c],
      fragment("? ILIKE ? ESCAPE '\\'", c.title, ^pattern) or
        fragment("? ILIKE ? ESCAPE '\\'", c.conditions, ^pattern) or
        fragment("? ILIKE ? ESCAPE '\\'", c.decision, ^pattern) or
        fragment("? ILIKE ? ESCAPE '\\'", c.rationale, ^pattern) or
        fragment(
          "EXISTS (SELECT 1 FROM unnest(?) AS opt WHERE opt ILIKE ? ESCAPE '\\')",
          c.options,
          ^pattern
        )
    )
  end

  defp apply_time_id_cursor(query, nil), do: query

  defp apply_time_id_cursor(query, %{t: t, id: id}) do
    where(query, [c], c.created_at < ^t or (c.created_at == ^t and c.id < ^id))
  end

  defp decode_time_id_cursor(nil, _fp), do: {:ok, nil}

  defp decode_time_id_cursor(token, fp) do
    with {:ok, %{"t" => ts, "id" => id}} <- Input.decode_cursor(token, fp, ~w(t id)),
         true <- is_binary(ts),
         {:ok, dt, 0} <- DateTime.from_iso8601(ts),
         {:ok, uuid} <- Input.parse_uuid(id, "cursor") do
      {:ok, %{t: dt, id: uuid}}
    else
      _ -> Input.invalid("cursor", "is invalid or does not match this query")
    end
  end

  defp decode_seq_cursor(nil, _fp), do: {:ok, nil}

  defp decode_seq_cursor(token, fp) do
    with {:ok, %{"seq" => seq}} <- Input.decode_cursor(token, fp, ~w(seq)),
         true <- is_integer(seq) and seq >= 1 do
      {:ok, %{seq: seq}}
    else
      _ -> Input.invalid("cursor", "is invalid or does not match this query")
    end
  end

  defp decode_id_cursor(nil, _fp), do: {:ok, nil}

  defp decode_id_cursor(token, fp) do
    with {:ok, %{"id" => id}} <- Input.decode_cursor(token, fp, ~w(id)),
         {:ok, uuid} <- Input.parse_uuid(id, "cursor") do
      {:ok, %{id: uuid}}
    else
      _ -> Input.invalid("cursor", "is invalid or does not match this query")
    end
  end

  defp build_page_entries(rows, limit, fingerprint, mapper) do
    {page_rows, has_more} = split_page(rows, limit)
    %{entries: Enum.map(page_rows, mapper), has_more: has_more, query_fingerprint: fingerprint}
  end

  defp split_page(rows, limit) do
    if length(rows) > limit do
      {Enum.take(rows, limit), true}
    else
      {rows, false}
    end
  end
end
