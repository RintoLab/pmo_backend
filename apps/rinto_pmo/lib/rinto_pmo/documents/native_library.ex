defmodule RintoPMO.Documents.NativeLibrary do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Documents.{Document, DocumentBlock, DocumentRevision, Revisions, WorkingCopy}
  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.Requirement

  def page(%{sort: sort, limit: limit, offset: offset} = filters) do
    matches =
      from(d in Document,
        as: :document,
        where: d.is_native and d.content_format == :blocks_v2 and is_nil(d.requirement_id),
        join: r in subquery(Revisions.latest()),
        on: r.document_id == d.id,
        as: :revision,
        join: t in DocumentBlock,
        on: t.revision_id == r.id and t.role == :title,
        as: :title_block
      )
      |> where([document: d], is_nil(d.archived_at) == ^(not filters.archived))
      |> filters_for(filters)
      |> Labels.filter_records(:document, filters)

    count_query = select(matches, [], %{total: count()})

    slice =
      matches
      |> order(sort, :content)
      |> limit(^limit)
      |> offset(^offset)
      |> select([document: d, revision: r, title_block: t], %{
        doc_id: d.id,
        revision_id: r.id,
        title: t.content
      })

    rows =
      from(total in subquery(count_query),
        left_join: page in subquery(slice),
        on: true,
        as: :title_block,
        left_join: d in Document,
        on: d.id == page.doc_id,
        as: :document,
        left_join: r in DocumentRevision,
        on: r.id == page.revision_id,
        as: :revision,
        select:
          {total.total, d, r, page.title,
           type(
             fragment(
               "(SELECT creator_id FROM document_revisions WHERE document_id = ? AND parent_id IS NULL AND title IS NULL)",
               d.id
             ),
             UUIDv7
           )}
      )
      |> order(sort, :title)
      |> Repo.all()

    [{total, _, _, _, _} | _] = rows

    documents =
      for {_, %Document{} = d, r, title, creator} <- rows,
          do: %{d | latest_revision: %{r | title: title}, creator_id: creator}

    %{documents: documents, total: total}
  end

  def requirement_candidates(requirement_id) do
    with {:ok, requirement_id} <- UUIDv7.cast(requirement_id),
         true <-
           Repo.exists?(
             from r in Requirement, where: r.id == ^requirement_id and is_nil(r.archived_at)
           ) do
      {:ok, candidates()}
    else
      _ -> {:error, :not_found, %{}}
    end
  end

  defp candidates do
    query =
      from d in Document,
        as: :document,
        where:
          d.is_native and d.content_format == :blocks_v2 and is_nil(d.archived_at) and
            is_nil(d.requirement_id) and not d.locked,
        join: r in subquery(Revisions.latest()),
        on: r.document_id == d.id,
        join: t in DocumentBlock,
        on: t.revision_id == r.id and t.role == :title,
        where: fragment("? ~ '[^[:space:]]'", t.content),
        where: not exists(from c in WorkingCopy, where: c.document_id == parent_as(:document).id),
        left_join: first in DocumentRevision,
        on: first.document_id == d.id and is_nil(first.parent_id) and is_nil(first.title),
        order_by: [desc: r.id],
        select: {d, r, t.content, first.creator_id}

    Enum.map(Repo.all(query), fn {d, r, title, creator} ->
      %{d | latest_revision: %{r | title: title}, creator_id: creator}
    end)
  end

  defp filters_for(query, filters) do
    Enum.reduce(filters, query, fn
      {:category_id, :none}, q ->
        where(q, [document: d], is_nil(d.category_id))

      {:category_id, id}, q when is_binary(id) ->
        where(q, [document: d], d.category_id == ^id)

      {:locked, value}, q when is_boolean(value) ->
        where(q, [document: d], d.locked == ^value)

      {:pin, value}, q when is_boolean(value) ->
        where(q, [document: d], d.pin == ^value)

      {:name, value}, q when is_binary(value) ->
        where(q, [title_block: t], fragment("strpos(lower(?), lower(?)) > 0", t.content, ^value))

      _, q ->
        q
    end)
  end

  defp order(query, sort, field) do
    query = order_by(query, [document: d], desc: d.pin)

    query =
      case sort do
        :title_asc ->
          order_by(query, [title_block: t], asc: fragment("lower(?)", field(t, ^field)))

        :title_desc ->
          order_by(query, [title_block: t], desc: fragment("lower(?)", field(t, ^field)))

        :revision_asc ->
          order_by(query, [revision: r], asc: r.inserted_at)

        :revision_desc ->
          order_by(query, [revision: r], desc: r.inserted_at)
      end

    order_by(query, [document: d], asc: d.id)
  end
end
