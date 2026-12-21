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
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.References.{Guard, Web}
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
  def directory(review_id, q \\ "") do
    documents = list_documents(review_id, q)

    case Enum.find(documents, &is_nil(&1.title)) do
      nil ->
        {:ok, documents}

      item ->
        Logger.warning("Draft book directory mapping is inconsistent: document_id=#{item.id}")
        {:error, :content_integrity_error}
    end
  end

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

  def update_document(review_id, id, attrs) do
    attrs = Web.normalize_fields(attrs, [:markdown])

    Repo.transact(fn repo ->
      review = lock_review!(review_id)
      document = get_document!(review.id, id)
      changeset = ReviewDocument.update_changeset(document, attrs)

      with :legacy <- document.content_source,
           {:ok, _valid} <- Changeset.apply_action(changeset, :update),
           :ok <- check_version(document, Changeset.get_field(changeset, :base_version)),
           :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:markdown], document)) do
        save_document(review, document, changeset)
      else
        :dedicated -> {:error, :content_integrity_error}
        error -> error
      end
    end)
    |> Guard.unwrap_error()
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

  defp check_version(%{version: version}, version), do: :ok
  defp check_version(_document, _version), do: {:error, :stale_review_document}

  defp save_document(review, document, changeset) do
    if Changeset.changed?(changeset, :title) or Changeset.changed?(changeset, :markdown) do
      with {:ok, saved} <-
             changeset |> Changeset.put_change(:version, document.version + 1) |> Repo.update() do
        snapshot!(saved)
        touch!(review)
        {:ok, saved}
      end
    else
      {:ok, document}
    end
  end

  defp snapshot!(document) do
    Repo.insert!(%DocumentRevision{
      document_id: document.id,
      title: document.title,
      markdown: document.markdown,
      version: document.version
    })
  end

  defp touch!(review),
    do: review |> Changeset.change(updated_at: DateTime.utc_now()) |> Repo.update!()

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
