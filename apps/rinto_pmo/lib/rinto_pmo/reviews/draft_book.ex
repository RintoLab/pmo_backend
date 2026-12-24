defmodule RintoPMO.Reviews.DraftBook do
  @moduledoc false

  import Ecto.Query
  alias Ecto.Changeset
  alias RintoPMO.Attachments.Dedicated
  alias RintoPMO.Documents.{ContentRevision, Document}
  alias RintoPMO.Documents.DocumentRevision, as: PhysicalRevision
  alias RintoPMO.References.Guard
  alias RintoPMO.Repo
  alias RintoPMO.Reviews
  alias RintoPMO.Reviews.{Authority, Content, DocumentRevision, Review, ReviewDocument}

  @current "tool:draft_book-show_document"
  @history "tool:draft_book-get_revision"
  @list "tool:draft_book-list_revisions"
  @create "tool:draft_book-document_create"
  @update "tool:draft_book-document_update"
  @reserved ~w(content_document_id document_revision_id content_source)

  def create(caller, book_id, attrs) do
    Authority.write(caller, @create, fn repo, auth ->
      with {:ok, book} <- lock_book(repo, book_id),
           :ok <- allowed_fields(attrs, ["document_id" | @reserved]),
           {:ok, input} <- insert_input(attrs),
           {:ok, source} <- Content.prepare(input.title, input.markdown),
           {:ok, d} <-
             repo.insert(%Document{
               is_native: false,
               content_format: :blocks_v2,
               status: nil,
               kind: nil
             }),
           {:ok, item} <-
             repo.insert(%ReviewDocument{
               review_id: book.id,
               document_id: d.id,
               content_source: :dedicated,
               markdown: nil
             }),
           {:ok, saved} <- append(repo, auth, book, item, d, nil, source, :create) do
        {:ok, {:changed, saved, fn _ -> true end}}
      end
    end)
    |> Guard.unwrap_error()
  end

  def update(caller, book_id, item_id, attrs) do
    Authority.write(caller, @update, fn repo, auth ->
      with {:ok, book} <- lock_book(repo, book_id),
           {:ok, item} <- fetch_item(repo, book_id, item_id, :lock),
           :ok <- allowed_fields(attrs, ["document_id" | @reserved]),
           {:ok, base} <- base_version(item, attrs),
           :ok <- check_base(item, base) do
        save(repo, auth, book, item, attrs)
      end
    end)
    |> Guard.unwrap_error()
  end

  defp save(_repo, _auth, book, %{content_source: :legacy} = item, attrs) do
    case Reviews.update_document(book.id, item.id, attrs) do
      {:ok, saved} ->
        outcome = if saved.version == item.version, do: :unchanged, else: :changed
        {:ok, {outcome, mark_result(saved, outcome), fn _ -> true end}}

      {:error, code, detail} ->
        {:error, {code, detail}}

      error ->
        error
    end
  end

  defp save(repo, auth, book, item, attrs) do
    with {:ok, current} <- Content.resolve(repo, item, :current),
         view = Content.item_view(item, current),
         {:ok, input} <-
           Changeset.apply_action(ReviewDocument.update_changeset(view, attrs), :update),
         {:ok, source} <- Content.prepare(input.title, input.markdown) do
      if {source.title, IO.iodata_to_binary(source.body)} == {current.title, current.markdown} do
        {:ok, {:unchanged, mark_result(view, :unchanged), fn _ -> true end}}
      else
        edit(repo, auth, book, item, current, source)
      end
    end
  end

  defp edit(repo, auth, book, item, current, source) do
    d =
      repo.one!(
        from d in Document,
          where: d.id == ^item.document_id and not d.is_native,
          lock: "FOR UPDATE"
      )

    parent = %PhysicalRevision{
      id: current.document_revision_id,
      document_id: d.id,
      blocks: current.blocks
    }

    item =
      repo.update!(
        Changeset.change(item, version: item.version + 1, updated_at: DateTime.utc_now())
      )

    with {:ok, saved} <- append(repo, auth, book, item, d, parent, source, :direct) do
      {:ok, {:changed, saved, fn _ -> true end}}
    end
  end

  defp append(repo, auth, book, item, d, parent, source, event) do
    blocks = Content.blocks(source, parent && parent.blocks, auth.actor_id)

    with {:ok, physical} <-
           ContentRevision.append_dedicated(repo, auth.actor, {d, parent}, blocks, event),
         location = location(physical),
         :ok <-
           Dedicated.bind(
             repo,
             location,
             Enum.map(blocks, & &1.content),
             auth.actor_id,
             &origin_read?(auth, parent && parent.id, &1)
           ),
         {:ok, business} <- record_revision(repo, item, physical),
         {:ok, _} <- repo.update(Changeset.change(book, updated_at: DateTime.utc_now())),
         {:ok, snapshot} <- Content.project(repo, item, business) do
      {:ok, Content.item_view(item, snapshot)}
    else
      {:error, {:stale_document, _}} -> {:error, :content_integrity_error}
      error -> error
    end
  end

  defp record_revision(repo, item, physical) do
    repo.insert(%DocumentRevision{
      document_id: item.id,
      content_document_id: item.document_id,
      document_revision_id: physical.id,
      version: item.version
    })
  end

  def check_attachment_upload(_repo, %{content_source: :legacy}, _base),
    do: {:error, :draft_book_attachment_unsupported}

  def check_attachment_upload(repo, item, base) do
    with :ok <- check_base(item, base),
         {:ok, _} <- Content.resolve(repo, item, :current),
         do: :ok
  end

  def read_document(caller, book_id, item_id) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, @current),
         {:ok, item} <- fetch_item(Repo, book_id, item_id),
         {:ok, revision} <- Content.resolve(Repo, item, :current),
         {:ok, current} <- Authority.read(caller),
         :ok <- Authority.need(current, @current) do
      {:ok, Content.item_view(item, revision)}
    end
  end

  def read_revision(caller, book_id, item_id, revision_id) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, @history),
         {:ok, item} <- fetch_item(Repo, book_id, item_id),
         {:ok, revision} <- Content.resolve(Repo, item, {:revision, revision_id}),
         {:ok, current} <- Authority.read(caller),
         :ok <- Authority.need(current, @history) do
      {:ok, revision}
    end
  end

  def revisions(caller, book_id, item_id) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, @list),
         {:ok, item} <- fetch_item(Repo, book_id, item_id),
         {:ok, versions} <- read_revision_titles(item),
         {:ok, current} <- Authority.read(caller),
         :ok <- Authority.need(current, @list) do
      {:ok, versions}
    end
  end

  defp read_revision_titles(item) do
    alias RintoPMO.Documents.DocumentBlock

    rows =
      Repo.all(
        from r in DocumentRevision,
          left_join: t in DocumentBlock,
          on: t.revision_id == r.document_revision_id and t.role == :title and t.position == 0,
          where: r.document_id == ^item.id,
          order_by: [desc: r.version],
          select: %{
            id: r.id,
            document_id: r.document_id,
            content_document_id: r.content_document_id,
            document_revision_id: r.document_revision_id,
            version: r.version,
            inserted_at: r.inserted_at,
            title: coalesce(r.title, t.content)
          }
      )

    if Enum.any?(rows, &is_nil(&1.title)),
      do: {:error, :content_integrity_error},
      else: {:ok, rows}
  end

  def fetch_item(repo, book, item, lock \\ :none) do
    q = from d in ReviewDocument, where: d.review_id == ^book and d.id == ^item
    q = if lock == :lock, do: lock(q, "FOR UPDATE"), else: q

    case repo.one(q) do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  def lock_book(repo, book_id) do
    case repo.one(from b in Review, where: b.id == ^book_id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      %{archived_at: nil} = book -> {:ok, book}
      _ -> {:error, :review_archived}
    end
  end

  def location(%PhysicalRevision{} = r) do
    %{document_id: r.document_id, revision_id: r.id, annotation_id: nil, reply_id: nil}
  end

  def location(%DocumentRevision{} = r) do
    %{
      document_id: r.content_document_id,
      revision_id: r.document_revision_id,
      annotation_id: nil,
      reply_id: nil
    }
  end

  def read_version?(auth, current?),
    do: Authority.allowed?(auth, @history) or (current? and Authority.allowed?(auth, @current))

  def origin_read?(auth, head, origin) do
    read_version?(auth, origin.revision_id == head) and
      (is_nil(origin.annotation_id) or
         Authority.allowed?(auth, "tool:draft_book-list_annotations"))
  end

  defp insert_input(attrs) do
    Changeset.apply_action(ReviewDocument.changeset(%ReviewDocument{}, attrs), :insert)
  end

  defp base_version(item, attrs) do
    changeset =
      item
      |> Changeset.cast(attrs, [:base_version], empty_values: [])
      |> Changeset.validate_required([:base_version])
      |> Changeset.validate_number(:base_version, greater_than: 0)

    with {:ok, input} <- Changeset.apply_action(changeset, :update), do: {:ok, input.base_version}
  end

  defp check_base(%{version: base}, base), do: :ok
  defp check_base(_, _), do: {:error, :stale_review_document}

  defp allowed_fields(attrs, reserved) do
    if Enum.any?(Map.keys(attrs), &(to_string(&1) in reserved)),
      do:
        {:error, {:validation_error, %{document: ["internal binding fields are not writable"]}}},
      else: :ok
  end

  defp mark_result(item, :unchanged), do: %{item | result: "unchanged"}
  defp mark_result(item, _), do: item
end
