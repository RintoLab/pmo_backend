defmodule RintoPMO.Reviews do
  @moduledoc """
  Worksets organize temporary documents around a purpose for human-directed work
  across sessions. The historical Reviews module and tables retain existing data.

  Reviews start open and can be marked completed or reopened. Completion does
  not prevent editing; archiving separately makes the collection read-only.

  Reviews own note identities and immutable business versions. Dedicated
  content is stored in a non-native document through the DraftBook boundary.
  """
  use RintoPMO, :context

  require Logger

  alias Ecto.Changeset
  alias RintoPMO.Cases.{Case, Snapshot}
  alias RintoPMO.Documents.{Document, DocumentBlock, DocumentLabel}
  alias RintoPMO.Knowledge.{Fact, FactRevision, Labels}
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Reviews.{Content, DocumentRevision, Review, ReviewDocument}

  def list_reviews(filters \\ %{}) do
    review_query()
    |> where([r], is_nil(r.archived_at) == ^(!Map.get(filters, :archived, false)))
    |> status_filter(Map.get(filters, :status))
    |> review_search(Map.get(filters, :q, ""))
    |> order_by([r], desc: r.updated_at, desc: r.id)
    |> Repo.all()
  end

  def get_review!(id), do: Repo.get!(review_query(), id)

  def create_review(attrs) do
    attrs = Web.normalize_fields(attrs, [:description])

    Guard.save([], Guard.prose(attrs, [:description]), fn repo ->
      %Review{} |> Review.changeset(attrs) |> repo.insert()
    end)
  end

  def update_review(id, attrs) do
    attrs = Web.normalize_fields(attrs, [:description])

    Repo.transact(fn repo ->
      review = lock_review!(id)

      with :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:description], review)) do
        review |> Review.changeset(attrs) |> repo.update()
      end
    end)
    |> Guard.unwrap_error()
  end

  def set_archived(id, archived) when is_boolean(archived) do
    Repo.transact(fn ->
      review = Repo.one!(from r in Review, where: r.id == ^id, lock: "FOR UPDATE")
      time = if archived, do: review.archived_at || DateTime.utc_now(), else: nil
      review |> Changeset.change(archived_at: time) |> Repo.update()
    end)
  end

  def list_documents(review_id, q \\ "") do
    get_review!(review_id)

    from(d in ReviewDocument,
      left_join: r in DocumentRevision,
      on: r.document_id == d.id and r.version == d.version,
      left_join: t in DocumentBlock,
      on: t.revision_id == r.document_revision_id and t.role == :title and t.position == 0,
      where: d.review_id == ^review_id,
      order_by: [d.inserted_at, d.id],
      select: %{
        id: d.id,
        review_id: d.review_id,
        version: d.version,
        inserted_at: d.inserted_at,
        updated_at: d.updated_at,
        title: coalesce(d.title, t.content),
        content_source: d.content_source
      }
    )
    |> document_search(q)
    |> Repo.all()
  end

  @doc false
  def directory(review_id, q \\ "", opts \\ []) do
    list_opts =
      opts
      |> Keyword.put_new(:q, q)
      |> Keyword.put_new(:include_labels, true)

    with {:ok, %{items: items}} <- list_book_documents(review_id, list_opts) do
      {:ok, items}
    end
  end

  @doc """
  Lists DraftBook documents inside one consistent read-only snapshot, verifying
  every item's dedicated document mapping and single-owner integrity before
  filtering, ordering (`inserted_at ASC, id ASC`), optional cursor pagination,
  and optional batch label loading.
  """
  def list_book_documents(review_id, opts \\ []) do
    Snapshot.read(fn -> list_book_documents_in_snapshot(review_id, opts) end)
  end

  defp list_book_documents_in_snapshot(review_id, opts) do
    with %Review{} = review <- Repo.get(Review, review_id),
         {:ok, total_count} <- verify_book_integrity(review_id) do
      review = %{review | document_count: total_count}
      q = Keyword.get(opts, :q, "")
      label_ids = Keyword.get(opts, :label_ids)
      label_match = Keyword.get(opts, :label_match, "any")
      include_labels? = Keyword.get(opts, :include_labels, true)
      after_cursor = Keyword.get(opts, :after_cursor)
      limit = Keyword.get(opts, :limit)

      query =
        from(d in ReviewDocument,
          join: r in DocumentRevision,
          on: r.document_id == d.id and r.version == d.version,
          join: t in DocumentBlock,
          on: t.revision_id == r.document_revision_id and t.role == :title and t.position == 0,
          where: d.review_id == ^review_id,
          order_by: [asc: d.inserted_at, asc: d.id],
          select: %{
            id: d.id,
            review_id: d.review_id,
            version: d.version,
            inserted_at: d.inserted_at,
            updated_at: d.updated_at,
            title: t.content,
            content_source: d.content_source,
            content_document_id: d.document_id
          }
        )
        |> document_search(q)
        |> book_label_filter(label_ids, label_match)
        |> after_book_cursor(after_cursor)
        |> maybe_limit_plus_one(limit)

      rows = Repo.all(query)

      {items, has_more} =
        if is_integer(limit) and length(rows) > limit do
          {Enum.take(rows, limit), true}
        else
          {rows, false}
        end

      items = maybe_load_book_labels(items, include_labels?)
      {:ok, %{review: review, items: items, has_more: has_more}}
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp maybe_load_book_labels(items, false), do: items

  defp maybe_load_book_labels(items, true) do
    labels_map =
      Labels.list_document_labels_batch(Repo, Enum.map(items, & &1.content_document_id))

    Enum.map(items, fn item ->
      Map.put(item, :content_labels, Map.get(labels_map, item.content_document_id, []))
    end)
  end

  defp verify_book_integrity(review_id) do
    rows =
      from(d in ReviewDocument,
        left_join: doc in Document,
        on: doc.id == d.document_id and not doc.is_native and doc.content_format == :blocks_v2,
        left_join: r in DocumentRevision,
        on:
          r.document_id == d.id and r.version == d.version and
            r.content_document_id == d.document_id,
        left_join: t in DocumentBlock,
        on: t.revision_id == r.document_revision_id and t.role == :title and t.position == 0,
        where: d.review_id == ^review_id,
        select: {d.id, d.content_source, d.document_id, doc.id, r.document_revision_id, t.content}
      )
      |> Repo.all()

    case Enum.find(rows, &invalid_book_item?/1) do
      {item_id, _, _, _, _, _} ->
        Logger.warning("Draft book directory mapping is inconsistent: document_id=#{item_id}")
        {:error, :content_integrity_error}

      nil ->
        doc_ids = Enum.map(rows, &elem(&1, 2))

        with :ok <- verify_book_single_owners(review_id, doc_ids) do
          {:ok, length(rows)}
        end
    end
  end

  defp invalid_book_item?({_item_id, :dedicated, doc_id, doc_id, rev_id, title})
       when is_binary(doc_id) and is_binary(rev_id) and is_binary(title),
       do: false

  defp invalid_book_item?(_), do: true

  defp verify_book_single_owners(_review_id, []), do: :ok

  defp verify_book_single_owners(review_id, doc_ids) do
    duplicate_within_book? = length(Enum.uniq(doc_ids)) != length(doc_ids)

    other_owner? =
      duplicate_within_book? or
        Repo.exists?(from c in Case, where: c.document_id in ^doc_ids) or
        Repo.exists?(from f in Fact, where: f.document_id in ^doc_ids) or
        Repo.exists?(from fr in FactRevision, where: fr.content_document_id in ^doc_ids) or
        Repo.exists?(from req in Requirement, where: req.document_id in ^doc_ids) or
        Repo.exists?(
          from rd in ReviewDocument,
            where: rd.document_id in ^doc_ids and rd.review_id != ^review_id
        )

    if other_owner? do
      Logger.warning("Draft book directory single-owner check failed: review_id=#{review_id}")

      {:error, :content_integrity_error}
    else
      :ok
    end
  end

  defp book_label_filter(query, nil, _match), do: query
  defp book_label_filter(query, [], _match), do: query

  defp book_label_filter(query, ids, "any") do
    matches = from b in DocumentLabel, where: b.label_id in ^ids, select: b.document_id
    where(query, [d], d.document_id in subquery(matches))
  end

  defp book_label_filter(query, ids, "all") do
    matches =
      from b in DocumentLabel,
        where: b.label_id in ^ids,
        group_by: b.document_id,
        having: count(b.label_id) == ^length(ids),
        select: b.document_id

    where(query, [d], d.document_id in subquery(matches))
  end

  defp after_book_cursor(query, nil), do: query

  defp after_book_cursor(query, {inserted_at, id}) do
    where(
      query,
      [d],
      d.inserted_at > ^inserted_at or (d.inserted_at == ^inserted_at and d.id > ^id)
    )
  end

  defp maybe_limit_plus_one(query, nil), do: query
  defp maybe_limit_plus_one(query, limit) when is_integer(limit), do: limit(query, ^(limit + 1))

  def get_document!(review_id, id),
    do: Repo.get_by!(ReviewDocument, id: id, review_id: review_id)

  @doc false
  def current_version(review_id, document_id) do
    Repo.one(
      from d in ReviewDocument,
        where: d.review_id == ^review_id and d.id == ^document_id,
        select: d.version
    )
  end

  @doc "Reads the current revision under the book and item selectors in one snapshot."
  def current_revision(review_id, document_id) do
    snapshot =
      from(d in ReviewDocument,
        left_join: r in DocumentRevision,
        on: r.document_id == d.id and r.version == d.version,
        where: d.review_id == ^review_id and d.id == ^document_id,
        select: {d, r}
      )
      |> Repo.one()

    case snapshot do
      {item, %DocumentRevision{} = revision} ->
        Content.project(Repo, item, revision)

      {item, nil} ->
        Logger.warning("Draft book current revision is missing: document_id=#{item.id}")
        {:error, :content_integrity_error}

      nil ->
        {:error, :not_found}
    end
  end

  def list_revisions(review_id, document_id) do
    document = get_document!(review_id, document_id)

    Repo.all(
      from r in DocumentRevision,
        where: r.document_id == ^document.id,
        order_by: [desc: r.version],
        select: struct(r, [:id, :document_id, :title, :version, :inserted_at])
    )
  end

  def get_revision!(review_id, document_id, revision_id) do
    document = get_document!(review_id, document_id)
    Repo.get_by!(DocumentRevision, id: revision_id, document_id: document.id)
  end

  defp review_query do
    from r in Review,
      left_join: d in ReviewDocument,
      on: d.review_id == r.id,
      group_by: r.id,
      select_merge: %{document_count: count(d.id)}
  end

  defp lock_review!(id) do
    review = Repo.one!(from r in Review, where: r.id == ^id, lock: "FOR UPDATE")
    if review.archived_at, do: Repo.rollback(:review_archived)
    review
  end

  defp status_filter(query, nil), do: query
  defp status_filter(query, status), do: where(query, [r], r.status == ^status)

  defp review_search(query, ""), do: query

  defp review_search(query, q) do
    pattern = search_pattern(q)
    where(query, [r], ilike(r.title, ^pattern) or ilike(r.description, ^pattern))
  end

  defp document_search(query, ""), do: query

  defp document_search(query, q) do
    pattern = search_pattern(q)

    where(
      query,
      [d, r, t],
      is_nil(coalesce(d.title, t.content)) or ilike(coalesce(d.title, t.content), ^pattern) or
        ilike(d.markdown, ^pattern) or
        ilike(
          fragment(
            "(SELECT string_agg(b.content, '' ORDER BY b.position) FROM document_blocks b WHERE b.revision_id = ? AND b.role = 'body')",
            r.document_revision_id
          ),
          ^pattern
        )
    )
  end

  defp search_pattern(q),
    do:
      "%" <>
        (q
         |> String.replace("\\", "\\\\")
         |> String.replace("%", "\\%")
         |> String.replace("_", "\\_")) <> "%"
end
