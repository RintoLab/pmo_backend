defmodule RintoPMO.Cases.Content do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Cases.{Access, Case, Input}

  alias RintoPMO.Documents.{
    ContentBlocks,
    ContentRevision,
    Document,
    DocumentBlock,
    DocumentRevision,
    Markdown
  }

  alias RintoPMO.Knowledge.{Fact, FactRevision, Request}
  alias RintoPMO.References
  alias RintoPMO.References.Guard
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Reviews.{Authority, ReviewDocument}

  def register(%Access{surface: :mcp, caller: nil}, _attrs), do: {:error, :unauthorized}

  def register(%Access{surface: :mcp, caller: caller} = access, attrs) do
    with :ok <- Input.keys(attrs, ~w(request_id title markdown)),
         {:ok, request_id} <- Input.id(attrs["request_id"], :request_id),
         :ok <- Input.title(attrs["title"]),
         :ok <- Input.text(attrs["markdown"], :markdown),
         {:ok, source} <- ContentBlocks.source(attrs["title"], attrs["markdown"]) do
      Authority.write(caller, "tool:case-register", fn _repo, _auth ->
        mcp_register_op(access, request_id, attrs, source)
      end)
      |> Guard.unwrap_error()
    end
  end

  def register(%Access{actor: actor} = access, attrs) do
    with :ok <- Input.keys(attrs, ~w(request_id title markdown)),
         {:ok, request_id} <- Input.id(attrs["request_id"], :request_id),
         :ok <- Input.title(attrs["title"]),
         :ok <- Input.text(attrs["markdown"], :markdown),
         {:ok, source} <- ContentBlocks.source(attrs["title"], attrs["markdown"]),
         {:ok, {outcome, receipt}} <-
           Request.run_with_status(
             "case_document_register",
             actor.id,
             request_id,
             Map.take(attrs, ~w(title markdown)),
             fn -> create(source, access) |> Input.transaction_result() end
           )
           |> Guard.unwrap_error() do
      receipt =
        if outcome == :replayed,
          do: maybe_backfill_case_document_id(receipt),
          else: receipt

      {:ok, Map.put(receipt, "replayed", outcome == :replayed)}
    end
  end

  def update(%Access{surface: :mcp, caller: nil}, _id, _attrs), do: {:error, :unauthorized}

  def update(%Access{surface: :mcp, caller: caller} = access, id, attrs) do
    with {:ok, id} <- Input.id(id, :id), {:ok, base} <- Input.correction(attrs) do
      Authority.write(caller, "tool:case-update", fn _repo, _auth ->
        mcp_update_op(access, id, base, attrs)
      end)
      |> Guard.unwrap_error()
    end
  end

  def update(access, id, attrs) do
    with {:ok, id} <- Input.id(id, :id), {:ok, base} <- Input.correction(attrs) do
      Repo.transact(fn ->
        do_update(access, id, base, attrs) |> Input.transaction_result()
      end)
      |> Guard.unwrap_error()
    end
  end

  defp mcp_register_op(%Access{actor: actor} = access, request_id, attrs, source) do
    case Request.run_with_status(
           "case_document_register",
           actor.id,
           request_id,
           Map.take(attrs, ~w(title markdown)),
           fn -> create(source, access) |> Input.transaction_result() end
         ) do
      {:ok, {:created, receipt}} ->
        {:ok, {:changed, Map.put(receipt, "replayed", false), fn _ -> true end}}

      {:ok, {:replayed, receipt}} ->
        receipt = receipt |> maybe_backfill_case_document_id() |> Map.put("replayed", true)
        {:ok, {:unchanged, receipt, fn _ -> true end}}

      error ->
        error
    end
  end

  defp mcp_update_op(access, id, base, attrs) do
    case do_update(access, id, base, attrs) |> Input.transaction_result() do
      {:ok, %{changed: true} = receipt} -> {:ok, {:changed, receipt, fn _ -> true end}}
      {:ok, %{changed: false} = receipt} -> {:ok, {:unchanged, receipt, fn _ -> true end}}
      error -> error
    end
  end

  defp do_update(access, id, base, attrs) do
    with {:ok, record} <- lock_case(id),
         {:ok, document} <- lock_document(record),
         {:ok, head} <- head(document.id),
         :ok <- check_base(head, base),
         {:ok, blocks, _refs} <- ContentBlocks.edit(head.blocks, attrs, access.actor.id),
         {title, markdown} <- ContentBlocks.title_and_markdown(blocks),
         :ok <- Input.title(title),
         :ok <- Input.text(markdown, :markdown) do
      update_blocks(record, document, head, blocks, access)
    end
  end

  def lock_case(id) do
    case Repo.one(from c in Case, where: c.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      record -> {:ok, record}
    end
  end

  def lock_document(%Case{document_id: id}) do
    case Repo.one(from d in dedicated_documents(), where: d.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :case_content_unavailable}
      document -> {:ok, document}
    end
  end

  def dedicated_documents do
    book_documents =
      from item in ReviewDocument, where: not is_nil(item.document_id), select: item.document_id

    requirement_documents =
      from item in Requirement, where: not is_nil(item.document_id), select: item.document_id

    fact_documents =
      from item in Fact, where: not is_nil(item.document_id), select: item.document_id

    fact_revision_documents =
      from item in FactRevision,
        where: not is_nil(item.content_document_id),
        select: item.content_document_id

    from d in Document,
      where: not d.is_native and d.content_format == :blocks_v2,
      where: d.id not in subquery(book_documents),
      where: d.id not in subquery(requirement_documents),
      where: d.id not in subquery(fact_documents),
      where: d.id not in subquery(fact_revision_documents)
  end

  def ordered_blocks, do: from(b in DocumentBlock, order_by: b.position)

  def head(document_id) do
    query =
      from r in DocumentRevision,
        join: d in subquery(dedicated_documents()),
        on: d.id == r.document_id,
        where: r.document_id == ^document_id and r.is_latest,
        preload: [blocks: ^ordered_blocks()]

    case Repo.one(query) do
      %DocumentRevision{blocks: [%{role: :title} | _]} = revision -> {:ok, revision}
      _ -> {:error, :case_content_unavailable}
    end
  end

  def touch!(record, changes \\ []) do
    minimum = DateTime.add(record.updated_at, 1, :microsecond)
    timestamp = Enum.max([DateTime.utc_now(), minimum], DateTime)

    record
    |> Ecto.Changeset.change(Keyword.put(changes, :updated_at, timestamp))
    |> Repo.update!()
  end

  defp create(source, access) do
    doc = Document.new_dedicated()

    with {:ok, doc} <- Repo.insert(doc),
         {:ok, revision} <-
           append(access, doc, nil, ContentBlocks.initialize(source, access.actor.id), :create),
         {:ok, record} <- Repo.insert(%Case{document_id: doc.id}) do
      {:ok, %{"id" => record.id, "revision_id" => revision.id, "content_document_id" => doc.id}}
    end
  end

  defp maybe_backfill_case_document_id(%{"content_document_id" => id} = receipt)
       when is_binary(id),
       do: receipt

  defp maybe_backfill_case_document_id(%{"id" => id} = receipt) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case Repo.one(
               from c in Case,
                 join: d in subquery(dedicated_documents()),
                 on: d.id == c.document_id,
                 where: c.id == ^uuid,
                 select: c.document_id
             ) do
          doc_id when is_binary(doc_id) -> Map.put(receipt, "content_document_id", doc_id)
          nil -> receipt
        end

      :error ->
        receipt
    end
  end

  defp maybe_backfill_case_document_id(receipt), do: receipt

  defp check_base(%{id: base}, base), do: :ok
  defp check_base(_, _), do: {:error, :case_revision_conflict}

  defp update_blocks(record, document, head, blocks, access) do
    if snapshot(head.blocks) == snapshot(blocks) do
      {:ok,
       %{id: record.id, revision_id: head.id, content_document_id: document.id, changed: false}}
    else
      with {:ok, new} <- append(access, document, head, blocks, :direct) do
        touch!(record)

        {:ok,
         %{id: record.id, revision_id: new.id, content_document_id: document.id, changed: true}}
      end
    end
  end

  defp snapshot(blocks), do: Enum.map(blocks, &{&1.role, &1.block_id, &1.content})

  defp append(access, document, head, blocks, source) do
    ContentRevision.append(Repo, access.actor, {document, head}, blocks, source,
      index: false,
      resolution_attachments: nil,
      reference_check: fn _repo, changed -> validate_references(access, changed) end
    )
    |> Guard.unwrap_error()
  end

  # The shared guard validates existence and binds uploads but does not grant
  # read access. Check the caller's own access before invoking it.
  defp validate_references(access, changed) do
    if Enum.all?(changed, fn {_old, text} -> valid_links?(access, text) end),
      do: :ok,
      else: Input.invalid(:markdown, "contains a reference that cannot be used here")
  end

  defp valid_links?(access, text) do
    case Markdown.links(text, &String.starts_with?(&1, "rinto://")) do
      {:ok, links} -> Enum.all?(links, &valid_link?(access, &1.url))
      _ -> false
    end
  end

  defp valid_link?(_, "rinto://case/" <> id), do: match?({:ok, _}, Input.id(id, :id))

  defp valid_link?(access, "rinto://" <> _ = uri) do
    case References.parse(uri) do
      {:ok, reference} -> reference_allowed?(access, reference.type)
      :error -> false
    end
  end

  defp valid_link?(_, _), do: true

  defp reference_allowed?(access, "attachment"),
    do: Access.allows?(access, "tool:attachment_download_url")

  defp reference_allowed?(access, type)
       when type in ~w(document block proposal annotation requirement draft_book),
       do: Access.allows?(access, "resource_template:rinto://#{type}/{id}")

  defp reference_allowed?(access, "task"), do: Access.human?(access)
  defp reference_allowed?(_, _), do: false
end
