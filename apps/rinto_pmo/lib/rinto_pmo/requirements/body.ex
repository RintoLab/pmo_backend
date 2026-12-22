defmodule RintoPMO.Requirements.Body do
  @moduledoc false
  import Ecto.Query
  require Logger

  alias RintoPMO.Attachments.Dedicated

  alias RintoPMO.Documents.{
    ContentBlocks,
    ContentRevision,
    Document,
    DocumentBlock,
    DocumentRevision
  }

  alias RintoPMO.References.Web
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Reviews.Content

  @current "resource_template:rinto://requirement/{id}"
  @history "tool:requirement-get_revision"
  @notes "tool:requirement-list_annotations"

  def current_grant, do: @current
  def history_grant, do: @history

  def resolve(_repo, %Requirement{content_source: :legacy, document_id: nil} = req, :current)
      when is_binary(req.title) and is_binary(req.description) do
    {:ok,
     %{
       id: req.id,
       content_source: :legacy,
       document_id: nil,
       body_revision_id: nil,
       parent_body_revision_id: nil,
       title: req.title,
       description: req.description,
       blocks: [],
       creator_id: nil,
       inserted_at: nil,
       current?: true
     }}
  end

  def resolve(_repo, %Requirement{content_source: :legacy, document_id: nil}, {:revision, _}),
    do: {:error, :legacy_content_not_connected}

  def resolve(repo, %Requirement{content_source: :dedicated, document_id: id} = req, selector)
      when is_binary(id) do
    with {:ok, d} <- document(repo, req),
         {:ok, revision} <- revision(repo, req, d, selector) do
      view(req, revision)
    end
  end

  def resolve(_repo, req, _selector), do: broken(req.id)

  def document(repo, req, mode \\ :read) do
    q =
      from d in Document,
        where:
          d.id == ^req.document_id and not d.is_native and d.content_format == :blocks_v2 and
            is_nil(d.requirement_id)

    q = if mode == :lock, do: lock(q, "FOR UPDATE"), else: q

    case repo.one(q) do
      nil -> broken(req.id)
      doc -> {:ok, doc}
    end
  end

  defp revision(repo, req, d, :current) do
    case repo.one(from v in DocumentRevision, where: v.document_id == ^d.id and v.is_latest) do
      nil -> broken(req.id)
      revision -> {:ok, repo.preload(revision, :blocks)}
    end
  end

  defp revision(repo, _req, d, {:revision, id}) do
    case repo.get_by(DocumentRevision, document_id: d.id, id: id) do
      nil -> {:error, :not_found}
      revision -> {:ok, repo.preload(revision, :blocks)}
    end
  end

  defp view(req, %DocumentRevision{blocks: [%{role: :title, position: 0} | rest]} = v) do
    if Enum.all?(rest, &(&1.role == :body)) do
      {title, markdown} = ContentBlocks.title_and_markdown(v.blocks)

      {:ok,
       %{
         id: req.id,
         content_source: :dedicated,
         document_id: v.document_id,
         body_revision_id: v.id,
         parent_body_revision_id: v.parent_id,
         title: title,
         description: markdown,
         blocks: v.blocks,
         creator_id: v.creator_id,
         inserted_at: v.inserted_at,
         current?: v.is_latest
       }}
    else
      broken(req.id)
    end
  end

  defp view(req, _), do: broken(req.id)

  def directory(_repo, %Requirement{content_source: :legacy, document_id: nil}),
    do: {:error, :legacy_content_not_connected}

  def directory(repo, %Requirement{content_source: :dedicated} = req) do
    with {:ok, d} <- document(repo, req) do
      rows =
        repo.all(
          from v in DocumentRevision,
            left_join: t in DocumentBlock,
            on: t.revision_id == v.id and t.role == :title and t.position == 0,
            where: v.document_id == ^d.id,
            order_by: [desc: v.id],
            select: %{
              body_revision_id: v.id,
              parent_body_revision_id: v.parent_id,
              creator_id: v.creator_id,
              inserted_at: v.inserted_at,
              current: v.is_latest,
              valid_title: not is_nil(t.id)
            }
        )

      if Enum.count(rows, & &1.current) == 1 and Enum.all?(rows, & &1.valid_title),
        do: {:ok, Enum.map(rows, &Map.delete(&1, :valid_title))},
        else: broken(req.id)
    end
  end

  def directory(_repo, req), do: broken(req.id)

  def append(repo, req, doc, parent, input, auth, supplied_fields \\ ~w(title description)) do
    with {:ok, source} <- ContentBlocks.source(input.title, input.description),
         :ok <- canonical_description(input.description, "description" in supplied_fields),
         blocks = Content.blocks(source, parent && parent.blocks, auth.actor_id),
         event = if(parent, do: :direct, else: :create),
         {:ok, v} <-
           ContentRevision.append_dedicated(repo, auth.actor, {doc, parent}, blocks, event),
         :ok <- bind(repo, v, parent, blocks, auth) do
      view(req, v)
    else
      {:error, {:stale_document, _}} ->
        broken(req.id)

      {:error, :validation_error, details} ->
        {:error, {:validation_error, description_errors(details)}}

      {:error, code, details} when is_atom(code) and is_map(details) ->
        {:error, {code, details}}

      {:error, {:unresolvable_references, _}} = error ->
        reference_error(error, supplied_fields)

      error ->
        error
    end
  end

  defp description_errors(%{markdown: errors} = details),
    do: details |> Map.delete(:markdown) |> Map.put(:description, errors)

  defp description_errors(details), do: details

  # The validator sees the full assembled revision. For a partial command,
  # its diagnostics can contain links from stored content. Do not expose
  # those details through a body write, even if it supplied a valid base ID.
  defp reference_error(error, fields) do
    if "title" in fields and "description" in fields,
      do: error,
      else: {:error, {:unresolvable_references, %{}}}
  end

  # Never turn server-side text preserved by a title-only command into a
  # normalization preview. A write credential need not have body read access.
  defp canonical_description(_description, false), do: :ok

  defp canonical_description(description, true) do
    case Web.normalize(description) do
      ^description -> :ok
      canonical -> {:error, {:content_preview_required, %{markdown: canonical}}}
    end
  end

  defp bind(repo, revision, parent, blocks, auth) do
    location = %{
      document_id: revision.document_id,
      revision_id: revision.id,
      annotation_id: nil,
      reply_id: nil
    }

    Dedicated.bind(repo, location, Enum.map(blocks, & &1.content), auth.actor_id, fn origin ->
      read_origin?(auth, parent, origin)
    end)
  end

  defp read_origin?(%{keys: :web}, _, _), do: true

  defp read_origin?(%{keys: keys}, parent, origin) do
    (@history in keys or
       (not is_nil(parent) and parent.id == origin.revision_id and @current in keys)) and
      (is_nil(origin.annotation_id) or @notes in keys)
  end

  def locate_current(query) do
    from r in query,
      left_join: d in Document,
      as: :requirement_body_document,
      on:
        d.id == r.document_id and not d.is_native and d.content_format == :blocks_v2 and
          is_nil(d.requirement_id),
      left_join: v in DocumentRevision,
      as: :requirement_body_revision,
      on: v.document_id == d.id and v.is_latest,
      left_join: t in DocumentBlock,
      as: :requirement_body_title,
      on: t.revision_id == v.id and t.role == :title and t.position == 0
  end

  def project_current(query) do
    from [r, requirement_body_revision: v, requirement_body_title: t] in query,
      select_merge: %{
        title:
          fragment(
            "CASE WHEN ? = 'legacy' THEN ? ELSE ? END",
            r.content_source,
            r.title,
            t.content
          ),
        body_revision_id: v.id,
        description:
          fragment(
            "CASE WHEN ? = 'legacy' THEN ? ELSE (SELECT coalesce(string_agg(b.content, '' ORDER BY b.position), '') FROM document_blocks b WHERE b.revision_id = ? AND b.role = 'body') END",
            r.content_source,
            r.description,
            v.id
          )
      }
  end

  def match_name(query, nil), do: query

  def match_name(query, name) do
    from [r, requirement_body_title: t] in query,
      where:
        (r.content_source == :dedicated and is_nil(t.id)) or
          fragment(
            "strpos(lower(CASE WHEN ? = 'legacy' THEN ? ELSE ? END), lower(?)) > 0",
            r.content_source,
            r.title,
            t.content,
            ^name
          )
  end

  def project_requirement(req, body),
    do: %{
      req
      | title: body.title,
        description: body.description,
        body_revision_id: body.body_revision_id,
        body_blocks: blocks(body)
    }

  def public(body, opts \\ []) do
    body
    |> Map.take([
      :id,
      :body_revision_id,
      :content_source,
      :title,
      :description,
      :creator_id,
      :inserted_at
    ])
    |> Map.merge(%{current: body.current?, blocks: blocks(body)})
    |> maybe_parent(body, opts)
  end

  defp maybe_parent(value, body, opts) do
    if opts[:with_parent],
      do: Map.put(value, :parent_body_revision_id, body.parent_body_revision_id),
      else: value
  end

  defp blocks(body),
    do: Enum.map(body.blocks, &Map.take(&1, [:role, :block_id, :position, :content]))

  def broken(req_id) do
    Logger.error("Requirement content integrity failure: requirement_id=#{req_id}")
    {:error, :content_integrity_error}
  end
end
