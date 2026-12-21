defmodule RintoPMO.Reviews do
  @moduledoc """
  Worksets organize temporary documents around a purpose for human-directed work
  across sessions. The historical Reviews module and tables retain existing data.

  Reviews start open and can be marked completed or reopened. Completion does
  not prevent editing; archiving separately makes the collection read-only.

  Notes have their own tables and never enter Documents, proposals, search indexing
  jobs. A save immediately replaces the current content and records a snapshot
  in the same transaction. The caller must name the version it read.
  """
  use RintoPMO, :context

  require Logger

  alias Ecto.Changeset
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Reviews.DocumentRevision
  alias RintoPMO.Reviews.Review
  alias RintoPMO.Reviews.ReviewDocument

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

    ReviewDocument
    |> where([d], d.review_id == ^review_id)
    |> document_search(q)
    |> order_by([d], asc: d.inserted_at, asc: d.id)
    |> select([d], struct(d, [:id, :review_id, :title, :version, :inserted_at, :updated_at]))
    |> Repo.all()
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
        select: {d.id, r}
      )
      |> Repo.one()

    case snapshot do
      {_, %DocumentRevision{} = revision} ->
        {:ok, revision}

      {item, nil} ->
        Logger.warning("Draft book current revision is missing: document_id=#{item}")
        {:error, :content_integrity_error}

      nil ->
        {:error, :not_found}
    end
  end

  def create_document(review_id, attrs) do
    attrs = Web.normalize_fields(attrs, [:markdown])

    Repo.transact(fn repo ->
      review = lock_review!(review_id)

      with {:ok, document} <-
             %ReviewDocument{review_id: review.id}
             |> ReviewDocument.changeset(attrs)
             |> repo.insert(),
           :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:markdown])) do
        snapshot!(document)
        touch!(review)
        {:ok, document}
      end
    end)
    |> Guard.unwrap_error()
  end

  def update_document(review_id, id, attrs) do
    attrs = Web.normalize_fields(attrs, [:markdown])

    Repo.transact(fn repo ->
      review = lock_review!(review_id)
      document = get_document!(review.id, id)
      changeset = ReviewDocument.update_changeset(document, attrs)

      with {:ok, _valid} <- Changeset.apply_action(changeset, :update),
           :ok <- check_version(document, Changeset.get_field(changeset, :base_version)),
           :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:markdown], document)) do
        save_document(review, document, changeset)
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
    where(query, [d], ilike(d.title, ^pattern) or ilike(d.markdown, ^pattern))
  end

  defp search_pattern(q),
    do:
      "%" <>
        (q
         |> String.replace("\\", "\\\\")
         |> String.replace("%", "\\%")
         |> String.replace("_", "\\_")) <> "%"
end
