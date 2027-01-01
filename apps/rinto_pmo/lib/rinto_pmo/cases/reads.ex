defmodule RintoPMO.Cases.Reads do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Cases.{
    Access,
    Case,
    Content,
    FactLink,
    Input,
    KnowledgeTargets,
    LabelLink,
    Paging,
    Snapshot
  }

  alias RintoPMO.Documents.{ContentBlocks, DocumentBlock, DocumentRevision}
  alias RintoPMO.Knowledge.Label

  def show(access, id, scope \\ nil, opts \\ []) do
    with :ok <- check_scope(scope), {:ok, id} <- Input.id(id, :id) do
      Snapshot.read(fn -> show_current(access, id, scope, opts) end)
    end
  end

  defp check_scope(nil), do: :ok
  defp check_scope("content"), do: :ok
  defp check_scope(_), do: Input.invalid(:scope, "must be content or omitted")

  defp show_current(access, id, scope, opts) do
    with %Case{} = record <- Repo.get(Case, id),
         {:ok, head} <- Content.head(record.document_id) do
      detail(access, record, head, scope, opts)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp detail(_, record, head, "content", opts) do
    {:ok,
     summary(record, head)
     |> Map.put(:blocks, blocks(head))
     |> maybe_content_ref(record.document_id, head.id, opts)}
  end

  defp detail(access, record, head, nil, opts) do
    with {:ok, labels} <- labels(record.id),
         {:ok, facts} <- peers(access, record.id, :fact),
         {:ok, habits} <- peers(access, record.id, :habit) do
      value = summary(record, head)
      {_, markdown} = ContentBlocks.title_and_markdown(head.blocks)

      value =
        Map.merge(value, %{
          markdown: markdown,
          creator_id: head.creator_id,
          inserted_at: record.inserted_at,
          labels: labels
        })
        |> optional(:facts, facts)
        |> optional(:habits, habits)
        |> maybe_content_ref(record.document_id, head.id, opts)

      {:ok, value}
    end
  end

  def labels(id) do
    if Repo.exists?(from c in Case, where: c.id == ^id),
      do: {:ok, Map.get(labels_for([id]), id, [])},
      else: {:error, :not_found}
  end

  def labels_for(ids) do
    from(l in Label,
      join: b in LabelLink,
      on: b.label_id == l.id,
      where: b.case_id in ^ids,
      order_by: [l.name, l.position, l.id],
      select: {b.case_id, l}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, label} -> Label.view(label) end)
  end

  defp optional(result, _key, :hidden), do: result
  defp optional(result, key, rows), do: Map.put(result, key, rows)

  defp peers(access, id, type) do
    if Access.detail?(access, type),
      do: KnowledgeTargets.preload(access, id, type),
      else: {:ok, :hidden}
  end

  # Called after selecting and authorizing the knowledge revision, within its
  # own read snapshot. This is deliberately not a call to case show.
  def preload_for_knowledge(access, type, id, selected) do
    if Access.detail?(access, :case) and linked_view?(access, type, selected) do
      records =
        from(c in Case,
          join: l in FactLink,
          on: l.case_id == c.id,
          where: l.fact_id == ^id,
          order_by: c.id
        )
        |> Repo.all()

      project(records, fn record, head ->
        {_, markdown} = ContentBlocks.title_and_markdown(head.blocks)
        Map.put(summary(record, head), :markdown, markdown)
      end)
    else
      {:ok, :hidden}
    end
  end

  defp linked_view?(_, _, nil), do: false
  defp linked_view?(access, type, %{only_pending: true}), do: Access.candidate?(access, type)
  defp linked_view?(_, _, _), do: true

  def revisions(access, id, attrs, opts \\ []) do
    scope = Paging.fingerprint({:case_revisions, access.actor.id, id})

    with {:ok, id} <- Input.id(id, :id),
         :ok <- Input.keys(attrs, ~w(limit cursor)),
         {:ok, limit} <- Paging.limit(attrs["limit"], 20),
         {:ok, cursor} <- Paging.cursor(attrs["cursor"], scope),
         {:ok, after_id} <- revision_cursor(cursor) do
      Snapshot.read(fn -> revision_page(id, after_id, limit, scope, opts) end)
    end
  end

  defp revision_cursor(nil), do: {:ok, nil}
  defp revision_cursor([id]), do: Input.id(id, :cursor)
  defp revision_cursor(_), do: Paging.invalid_cursor()

  defp revision_page(id, after_id, limit, scope, opts) do
    with {:ok, document_id} <- document_id(id) do
      rows =
        from(r in DocumentRevision,
          where: r.document_id == ^document_id,
          order_by: [desc: r.id],
          limit: ^(limit + 1),
          select: map(r, [:id, :parent_id, :creator_id, :inserted_at])
        )
        |> after_revision(after_id)
        |> Repo.all()

      {rows, cursor} = Paging.page(rows, limit, scope, &[&1.id])

      items =
        Enum.map(rows, fn row ->
          row
          |> Map.put(:revision_id, row.id)
          |> maybe_content_ref(document_id, row.id, opts)
        end)

      {:ok, %{items: items, next_cursor: cursor}}
    end
  end

  defp after_revision(q, nil), do: q
  defp after_revision(q, id), do: where(q, [r], r.id < ^id)

  def revision(id, revision_id, opts \\ []) do
    with {:ok, id} <- Input.id(id, :id),
         {:ok, revision_id} <- Input.id(revision_id, :revision_id) do
      Snapshot.read(fn -> read_revision(id, revision_id, opts) end)
    end
  end

  defp read_revision(id, rid, opts) do
    with {:ok, document_id} <- document_id(id),
         %DocumentRevision{blocks: [%{role: :title, content: title} | _]} = revision <-
           Repo.one(
             from r in DocumentRevision,
               where: r.id == ^rid and r.document_id == ^document_id,
               preload: [blocks: ^Content.ordered_blocks()]
           ) do
      {:ok,
       %{id: id, revision_id: rid, title: title, blocks: blocks(revision)}
       |> maybe_content_ref(document_id, rid, opts)}
    else
      nil -> {:error, :not_found}
      %DocumentRevision{} -> {:error, :case_content_unavailable}
      error -> error
    end
  end

  defp maybe_content_ref(view, document_id, revision_id, opts) do
    if opts[:include_content_ref],
      do: Map.merge(view, %{content_document_id: document_id, document_revision_id: revision_id}),
      else: view
  end

  defp document_id(id) do
    case Repo.one(
           from c in Case,
             join: d in subquery(Content.dedicated_documents()),
             on: d.id == c.document_id,
             where: c.id == ^id,
             select: d.id
         ) do
      nil -> {:error, :not_found}
      document_id -> {:ok, document_id}
    end
  end

  defp blocks(head) do
    [_title | body] = head.blocks
    Enum.map(body, &Map.take(&1, [:block_id, :content]))
  end

  def list(access, attrs, kind) when kind in [:list, :search] do
    allowed =
      ~w(pending_delete label_ids label_match limit cursor view sort offset) ++
        if(kind == :search, do: ["q"], else: [])

    with :ok <- Input.keys(attrs, allowed),
         {:ok, filters} <- parse_list(access, attrs, kind),
         :ok <- validate_sort(attrs),
         scope = Paging.fingerprint({:case_query, access, filters}),
         {:ok, cursor} <- Paging.cursor(attrs["cursor"], scope),
         {:ok, order} <- order_cursor(cursor) do
      Snapshot.read(fn -> sorted_page(attrs, filters, order, scope) end)
    end
  end

  defp sorted_page(%{"sort" => "revision_desc"} = attrs, filters, _, _),
    do: updated_page(filters, attrs["offset"] || 0)

  defp sorted_page(_, filters, order, scope), do: list_page(filters, order, scope)

  defp validate_sort(attrs) do
    cond do
      not Map.has_key?(attrs, "sort") and not Map.has_key?(attrs, "offset") ->
        :ok

      attrs["sort"] == "revision_desc" and is_nil(attrs["cursor"]) and
          Map.get(attrs, "offset", 0) in 0..2_147_483_647 ->
        :ok

      true ->
        Input.invalid(:sort, "use revision_desc with a nonnegative offset and no cursor")
    end
  end

  defp updated_page(filters, offset) do
    query =
      from(c in Case,
        join: r in DocumentRevision,
        on: r.document_id == c.document_id and r.is_latest
      )
      |> by_pending(filters.pending)
      |> by_labels(filters.labels)
      |> by_query(filters.q)

    total = Repo.aggregate(query, :count)
    limit = filters.limit

    items =
      from([c, r] in query,
        order_by: [desc: r.inserted_at, desc: c.id],
        limit: ^limit,
        offset: ^offset,
        select: c
      )
      |> Repo.all()

    tags = if filters.view == :full, do: labels_for(Enum.map(items, & &1.id)), else: %{}

    with {:ok, results} <-
           project(items, fn record, head ->
             Map.put(list_item(record, head, filters.view, tags), :updated_at, head.inserted_at)
           end) do
      {:ok, %{items: results, next_cursor: nil, total: total}}
    end
  end

  defp parse_list(access, attrs, kind) do
    with {:ok, limit} <- Paging.limit(attrs["limit"], 20),
         {:ok, text} <- search_text(kind, attrs["q"]),
         {:ok, view} <- list_view(access, attrs["view"]),
         {:ok, tags} <- labels_filter(attrs),
         :ok <- validate_pending(attrs["pending_delete"]) do
      {:ok, %{labels: tags, q: text, view: view, limit: limit, pending: attrs["pending_delete"]}}
    end
  end

  defp validate_pending(value) when value in [nil, true, false], do: :ok
  defp validate_pending(_), do: Input.invalid(:pending_delete, "must be boolean")

  defp search_text(:list, nil), do: {:ok, nil}

  defp search_text(:search, q) when is_binary(q) and byte_size(q) <= 256 do
    with :ok <- Input.text(q, :q), do: {:ok, String.trim(q)}
  end

  defp search_text(_, _), do: Input.invalid(:q, "must be nonblank and at most 256 UTF-8 bytes")

  defp list_view(_access, view) when view in [nil, "essential"], do: {:ok, :essential}

  defp list_view(access, "full") do
    if Access.detail?(access, :case), do: {:ok, :full}, else: {:error, :forbidden}
  end

  defp list_view(_, _), do: Input.invalid(:view, "must be essential or full")

  defp labels_filter(attrs) do
    case {attrs["label_ids"], attrs["label_match"]} do
      {nil, nil} ->
        {:ok, nil}

      {ids, mode} when is_list(ids) and length(ids) in 1..50 and mode in [nil, "all", "any"] ->
        with {:ok, ids} <- cast_ids(ids), do: {:ok, {Enum.sort(Enum.uniq(ids)), mode || "all"}}

      _ ->
        Input.invalid(:label_ids, "provide direct labels to use label_match")
    end
  end

  defp cast_ids(ids) do
    Enum.reduce_while(ids, {:ok, []}, fn raw, {:ok, acc} ->
      case Input.id(raw, :label_ids) do
        {:ok, id} -> {:cont, {:ok, [id | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp order_cursor(nil), do: {:ok, nil}

  defp order_cursor([date, id]) when is_binary(date) do
    with {:ok, time, 0} <- DateTime.from_iso8601(date), {:ok, id} <- Input.id(id, :cursor) do
      {:ok, {time, id}}
    else
      _ -> Paging.invalid_cursor()
    end
  end

  defp order_cursor(_), do: Paging.invalid_cursor()

  defp list_page(filters, order, scope) do
    rows =
      from(c in Case, order_by: [desc: c.inserted_at, desc: c.id], limit: ^(filters.limit + 1))
      |> by_pending(filters.pending)
      |> by_labels(filters.labels)
      |> by_query(filters.q)
      |> by_order(order)
      |> Repo.all()

    {items, next} =
      Paging.page(rows, filters.limit, scope, &[DateTime.to_iso8601(&1.inserted_at), &1.id])

    tags = if filters.view == :full, do: labels_for(Enum.map(items, & &1.id)), else: %{}

    with {:ok, results} <-
           project(items, fn record, head -> list_item(record, head, filters.view, tags) end) do
      {:ok, %{items: results, next_cursor: next}}
    end
  end

  defp list_item(record, head, :full, tags) do
    {_, markdown} = ContentBlocks.title_and_markdown(head.blocks)
    Map.merge(summary(record, head), %{markdown: markdown, labels: Map.get(tags, record.id, [])})
  end

  defp list_item(record, head, :essential, _), do: summary(record, head)

  defp by_pending(q, nil), do: q
  defp by_pending(q, value), do: where(q, [c], c.pending_delete == ^value)
  defp by_labels(q, nil), do: q

  defp by_labels(q, {ids, mode}) do
    matches = from l in LabelLink, where: l.label_id in ^ids, select: l.case_id

    matches =
      if mode == "all",
        do: from(l in matches, group_by: l.case_id, having: count(l.label_id) == ^length(ids)),
        else: matches

    where(q, [c], c.id in subquery(matches))
  end

  defp by_query(q, nil), do: q

  defp by_query(q, value) do
    escaped = String.replace(value, ~r/[\\%_]/, fn char -> "\\" <> char end)
    pattern = "%" <> escaped <> "%"

    found =
      from r in DocumentRevision,
        join: b in DocumentBlock,
        on: b.revision_id == r.id,
        where: r.is_latest,
        group_by: r.document_id,
        having:
          fragment(
            "coalesce(max(?) FILTER (WHERE ? = 'title'), '') ILIKE ? OR coalesce(string_agg(?, '' ORDER BY ?) FILTER (WHERE ? = 'body'), '') ILIKE ?",
            b.content,
            b.role,
            ^pattern,
            b.content,
            b.position,
            b.role,
            ^pattern
          ),
        select: r.document_id

    where(q, [c], c.document_id in subquery(found))
  end

  defp by_order(q, nil), do: q

  defp by_order(q, {time, id}),
    do: where(q, [c], c.inserted_at < ^time or (c.inserted_at == ^time and c.id < ^id))

  defp project([], _fun), do: {:ok, []}

  defp project(rows, fun) do
    ids = Enum.map(rows, & &1.document_id)

    revisions =
      from(r in DocumentRevision,
        join: d in subquery(Content.dedicated_documents()),
        on: d.id == r.document_id,
        where: r.is_latest and r.document_id in ^ids,
        preload: [blocks: ^Content.ordered_blocks()]
      )
      |> Repo.all()
      |> Map.new(&{&1.document_id, &1})

    Enum.reduce_while(rows, {:ok, []}, fn record, {:ok, acc} ->
      case revisions[record.document_id] do
        %DocumentRevision{blocks: [%{role: :title} | _]} = head ->
          {:cont, {:ok, [fun.(record, head) | acc]}}

        _ ->
          {:halt, {:error, :case_content_unavailable}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp summary(record, %{blocks: [%{content: title} | _]} = head),
    do: %{
      id: record.id,
      revision_id: head.id,
      title: title,
      pending_delete: record.pending_delete
    }
end
