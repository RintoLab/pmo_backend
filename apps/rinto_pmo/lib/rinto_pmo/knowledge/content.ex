defmodule RintoPMO.Knowledge.Content do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Attachments.Dedicated
  alias RintoPMO.Documents.{ContentBlocks, ContentRevision, Document, DocumentRevision}
  alias RintoPMO.Knowledge.{Fact, FactRevision}
  alias RintoPMO.Reviews.{Authority, Content}

  def grant(auth, type) do
    if Authority.allowed?(auth, "tool:#{type}-show") or
         Authority.allowed?(auth, "resource_template:rinto://#{type}/{id}"),
       do: :ok,
       else: {:error, :forbidden}
  end

  def dedicated_document(repo) do
    true = repo.in_transaction?()
    repo.insert(%Document{is_native: false, content_format: :blocks_v2, kind: nil, status: nil})
  end

  def fetch(repo, %Fact{id: id} = record, revision_id) do
    case repo.get_by(FactRevision, fact_id: id, id: revision_id) do
      nil -> {:error, :not_found}
      revision -> resolve(repo, record, revision)
    end
  end

  def resolve(
        _repo,
        %Fact{content_source: :legacy, document_id: nil, id: id},
        %FactRevision{
          fact_id: id,
          content_document_id: nil,
          document_revision_id: nil,
          subject: subject,
          statement: statement
        } = revision
      )
      when is_binary(subject) and is_binary(statement) do
    {:ok, %{revision: revision, title: subject, markdown: statement, blocks: [], physical: nil}}
  end

  def resolve(
        repo,
        %Fact{content_source: :dedicated, document_id: doc, id: id},
        %FactRevision{
          fact_id: id,
          content_document_id: doc,
          document_revision_id: version
        } = revision
      )
      when is_binary(doc) and is_binary(version) do
    query =
      from v in DocumentRevision,
        join: d in Document,
        on: d.id == v.document_id and not d.is_native and d.content_format == :blocks_v2,
        where: v.document_id == ^doc and v.id == ^version,
        preload: :blocks

    case repo.one(query) do
      %DocumentRevision{blocks: [%{position: 0, role: :title} | body]} = physical ->
        if Enum.all?(body, &(&1.role == :body)) do
          {title, markdown} = ContentBlocks.title_and_markdown(physical.blocks)

          {:ok,
           %{
             revision: revision,
             title: title,
             markdown: markdown,
             blocks: physical.blocks,
             physical: physical
           }}
        else
          {:error, :content_integrity_error}
        end

      _ ->
        {:error, :content_integrity_error}
    end
  end

  def resolve(_repo, _record, _revision), do: {:error, :content_integrity_error}

  def append(repo, auth, record, base, source, event) do
    with {:ok, doc} <- lock_document(repo, record),
         {:ok, tail} <- tail(repo, doc, event),
         blocks = Content.blocks(source, alignment(base, tail), auth.actor_id),
         {:ok, version} <-
           ContentRevision.append_dedicated(repo, auth.actor, {doc, tail}, blocks, event),
         :ok <- bind(repo, auth, record.type, version, blocks) do
      {:ok, version}
    else
      {:error, {:stale_document, _}} -> {:error, :content_integrity_error}
      error -> error
    end
  end

  def location(%DocumentRevision{} = version) do
    %{
      document_id: version.document_id,
      revision_id: version.id,
      annotation_id: nil,
      reply_id: nil
    }
  end

  def origin_read?(auth, type, origin) do
    grant(auth, type) == :ok and
      (is_nil(origin.annotation_id) or Authority.allowed?(auth, "tool:#{type}-list_annotations"))
  end

  defp lock_document(repo, %Fact{content_source: :dedicated, document_id: id})
       when is_binary(id) do
    case repo.one(
           from d in Document,
             where: d.id == ^id and not d.is_native and d.content_format == :blocks_v2,
             lock: "FOR UPDATE"
         ) do
      nil -> {:error, :content_integrity_error}
      doc -> {:ok, doc}
    end
  end

  defp lock_document(_, _), do: {:error, :content_integrity_error}
  defp tail(_repo, _doc, :create), do: {:ok, nil}

  defp tail(repo, doc, :direct) do
    case repo.one(
           from v in DocumentRevision,
             where: v.document_id == ^doc.id and v.is_latest,
             preload: :blocks
         ) do
      %DocumentRevision{blocks: [%{position: 0, role: :title} | _]} = tail -> {:ok, tail}
      _ -> {:error, :content_integrity_error}
    end
  end

  defp alignment(%{blocks: blocks}, _), do: blocks
  # No approved base on a first-rejected retry: inherit the mandatory title
  # identity, but not any rejected body block identity.
  defp alignment(nil, %DocumentRevision{blocks: [title | _]}), do: [title]
  defp alignment(nil, nil), do: nil

  defp bind(repo, auth, type, version, blocks) do
    Dedicated.bind(
      repo,
      location(version),
      Enum.map(blocks, & &1.content),
      auth.actor_id,
      &origin_read?(auth, type, &1)
    )
  end
end
