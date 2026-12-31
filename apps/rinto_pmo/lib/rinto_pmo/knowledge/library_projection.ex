defmodule RintoPMO.Knowledge.LibraryProjection do
  @moduledoc false

  import Ecto.Query
  alias RintoPMO.Knowledge.{Change, Content, Fact, FactRevision, Labels}
  alias RintoPMO.Repo

  def effective(type, %{id: nil, confirmed: confirmed, archived: archived})
      when confirmed == false or archived == true,
      do: {:ok, %{tab: type, records: [], labels: Labels.list()}}

  def effective(type, %{id: id} = filters) do
    query =
      type
      |> Fact.of_type()
      |> Labels.filter_records(type, filters)
      |> join(:inner, [f], r in FactRevision,
        on: r.fact_id == f.id and r.id == f.current_revision_id and r.status == :confirmed
      )
      |> where([f], is_nil(f.archived_at))
      |> select([f, r], {f, r})

    case id do
      nil -> effective_list(type, query)
      id -> effective_one(type, query, id)
    end
  end

  # Include an unconfirmed Fact once, keeping its effective title when available.
  # Habits expose only the effective revision on this surface.
  def updated_page(type, filters) do
    query = type |> updated_query(filters) |> by_confirmation(filters.confirmed)
    total = Repo.aggregate(query, :count)
    limit = filters.limit
    offset = filters.offset || 0

    rows =
      from([f, c, p] in query,
        order_by: [desc: fragment("GREATEST(?, ?)", c.proposed_at, p.proposed_at), desc: f.id],
        limit: ^limit,
        offset: ^offset,
        select:
          {f, c, p,
           type(fragment("GREATEST(?, ?)", c.proposed_at, p.proposed_at), :utc_datetime_usec)}
      )
      |> Repo.all()

    with {:ok, records} <- Change.map_all(rows, &updated_row/1) do
      {:ok,
       %{
         tab: type,
         records: records,
         labels: Labels.list(),
         total: total
       }}
    end
  end

  defp updated_query(type, filters) do
    include_pending = type == :fact

    query =
      from f in Fact.of_type(type),
        left_join: c in FactRevision,
        on: c.id == f.current_revision_id and c.fact_id == f.id and c.status == :confirmed,
        left_join: p in FactRevision,
        on:
          ^include_pending and p.id == f.pending_revision_id and p.fact_id == f.id and
            p.status == :pending,
        where: is_nil(f.archived_at) and (not is_nil(c.id) or not is_nil(p.id))

    Labels.filter_records(query, type, filters)
  end

  defp by_confirmation(query, true), do: where(query, [_, _, p], is_nil(p.id))
  defp by_confirmation(query, false), do: where(query, [_, _, p], not is_nil(p.id))
  defp by_confirmation(query, nil), do: query

  defp updated_row({record, current, pending, updated}) do
    with {:ok, row} <- effective_row({record, current || pending}) do
      {:ok, Map.merge(row, %{updated_at: updated, pending_revision_id: pending && pending.id})}
    end
  end

  def management(type, %{id: id} = filters, after_id, limit) do
    query = type |> Fact.of_type() |> Labels.filter_records(type, filters)

    case id do
      nil -> pending_list(type, query, after_id, limit)
      id -> management_one(type, query, id)
    end
  end

  defp effective_list(type, query) do
    with {:ok, records} <-
           query |> order_by([f], f.id) |> Repo.all() |> Change.map_all(&effective_row/1) do
      {:ok, %{tab: type, records: records, labels: Labels.list()}}
    end
  end

  defp effective_one(type, query, id) do
    with {_, rev} = row <- Repo.one(where(query, [f], f.id == ^id)),
         {:ok, detail} <- effective_row(row),
         {:ok, labels} <- Labels.list_for(type, id) do
      changes =
        type
        |> Change.list(id)
        |> Enum.filter(&(&1.version["revision_id"] == rev.id))
        |> Enum.map(&Map.put(&1, :version, Map.take(&1.version, ["revision_id", "content_seq"])))

      {:ok, %{tab: type, detail: detail, labels: labels, changes: changes}}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp effective_row({record, revision}) do
    with {:ok, snapshot} <- Content.resolve(Repo, record, revision) do
      item = %{
        type: record.type,
        id: record.id,
        revision_id: revision.id,
        content_source: record.content_source,
        title: snapshot.title,
        applies_to: revision.applies_to,
        reference: record.habit_reference
      }

      {:ok, sequence(item, record.type, revision.habit_content_seq)}
    end
  end

  defp pending_list(type, query, after_id, limit) do
    query =
      from f in query,
        join: r in FactRevision,
        on: r.fact_id == f.id and r.id == f.pending_revision_id and r.status == :pending,
        where: is_nil(f.archived_at),
        order_by: [asc: f.id],
        limit: ^(limit + 1),
        select: {f, r}

    query = if after_id, do: where(query, [f], f.id > ^after_id), else: query
    {visible, excess} = Enum.split(Repo.all(query), limit)

    with {:ok, rows} <-
           Change.map_all(visible, fn {record, revision} -> management_row(record, revision) end) do
      next = if excess != [], do: List.last(rows).id
      {:ok, %{tab: type, projection: :management, records: rows, labels: Labels.list()}, next}
    end
  end

  defp management_one(type, query, id) do
    case Repo.one(where(query, [f], f.id == ^id)) do
      nil ->
        {:error, :not_found}

      record ->
        selector = record.pending_revision_id || record.current_revision_id

        with {:ok, revision} <- find_revision(record, selector),
             {:ok, detail} <- management_row(record, revision),
             {:ok, labels} <- Labels.list_for(type, id) do
          {:ok, %{tab: type, projection: :management, detail: detail, labels: labels}, nil}
        end
    end
  end

  defp find_revision(_record, nil), do: {:ok, nil}

  defp find_revision(record, id) do
    case Repo.get_by(FactRevision, fact_id: record.id, id: id) do
      nil -> {:error, :content_integrity_error}
      revision -> {:ok, revision}
    end
  end

  defp management_row(record, revision) do
    with {:ok, title} <- display_title(record, revision) do
      row = %{
        type: record.type,
        id: record.id,
        content_source: record.content_source,
        title: title,
        current_revision_id: record.current_revision_id,
        pending_revision_id: record.pending_revision_id,
        archived_at: record.archived_at,
        can_resubmit: can_resubmit?(record)
      }

      {:ok, sequence(row, record.type, record.habit_content_seq)}
    end
  end

  defp display_title(_, nil), do: {:ok, ""}

  defp display_title(record, revision) do
    with {:ok, snapshot} <- Content.resolve(Repo, record, revision),
         do: {:ok, snapshot.title}
  end

  defp can_resubmit?(%{
         id: id,
         content_source: :dedicated,
         archived_at: nil,
         current_revision_id: nil,
         pending_revision_id: nil
       }) do
    Repo.exists?(
      from r in FactRevision,
        where: r.fact_id == ^id and r.status == :rejected and is_nil(r.base_revision_id)
    )
  end

  defp can_resubmit?(_), do: false

  defp sequence(row, :habit, seq), do: Map.put(row, :content_seq, seq)
  defp sequence(row, :fact, _), do: row
end
