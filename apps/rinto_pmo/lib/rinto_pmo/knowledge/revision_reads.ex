defmodule RintoPMO.Knowledge.RevisionReads do
  @moduledoc false

  import Ecto.Query
  alias RintoPMO.Knowledge.{Content, Fact, FactReads, FactRevision}
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.Authority

  @directory_limit 50

  def authorized(caller, type, read) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Content.grant(auth, type) do
      result = read.()

      with {:ok, current} <- Authority.read(caller),
           :ok <- Content.grant(current, type),
           do: result
    end
  end

  def record(type, id) do
    with {:ok, id} <- cast(id),
         %Fact{} = record <- Repo.get(Fact.of_type(type), id) do
      {:ok, record}
    else
      _ -> {:error, :not_found}
    end
  end

  def exact(record, id, opts \\ []) do
    with {:ok, id} <- cast(id),
         {:ok, snapshot} <- Content.fetch(Repo, record, id) do
      header = header(record, snapshot.revision, opts)
      {:ok, header, snapshot}
    end
  end

  def wire_content(%{content_source: :legacy} = header, %{revision: revision}) do
    Map.merge(header, Map.take(revision, [:subject, :statement, :applies_to, :evidence]))
  end

  def wire_content(header, snapshot) do
    Map.put(
      header,
      :blocks,
      Enum.map(snapshot.blocks, &Map.take(&1, [:position, :role, :block_id, :content]))
    )
  end

  def directory(record, %{content_seq: seq} = opts) when is_integer(seq) do
    if record.type == :habit do
      query =
        from r in by_record(record), where: r.habit_content_seq == ^seq and r.status == :confirmed

      case Repo.one(query) do
        nil -> {:error, :not_found}
        revision -> {:ok, directory_view(record, [revision], opts), nil}
      end
    else
      {:error, :bad_request}
    end
  end

  def directory(record, opts) do
    query = by_record(record)
    query = if opts[:after], do: where(query, [r], r.id < ^opts.after), else: query
    rows = Repo.all(from r in query, order_by: [desc: r.id], limit: @directory_limit + 1)
    {visible, excess} = Enum.split(rows, @directory_limit)
    next = if excess != [], do: List.last(visible).id
    {:ok, directory_view(record, visible, opts), next}
  end

  def fingerprint(record) do
    {record.content_source, record.current_revision_id, record.pending_revision_id,
     record.habit_content_seq, record.archived_at}
  end

  def unchanged(record) do
    with {:ok, current} <- record(record.type, record.id) do
      if fingerprint(record) == fingerprint(current),
        do: :ok,
        else: {:error, :knowledge_read_changed}
    end
  end

  defp directory_view(record, rows, opts) do
    header_opts = [include_content_ref: Map.get(opts, :include_content_ref, false)]

    %{
      type: record.type,
      id: record.id,
      content_source: record.content_source,
      current_revision_id: record.current_revision_id,
      pending_revision_id: record.pending_revision_id,
      revisions: Enum.map(rows, &header(record, &1, header_opts))
    }
  end

  defp header(record, revision, opts) do
    data = %{
      type: record.type,
      id: record.id,
      content_source: record.content_source,
      revision_id: revision.id,
      base_revision_id: revision.base_revision_id,
      classification: FactReads.classify(record, revision),
      archived_at: record.archived_at,
      proposed_at: revision.proposed_at,
      proposed_by: revision.proposed_via["actor_id"]
    }

    data =
      if record.type == :habit,
        do: Map.put(data, :content_seq, revision.habit_content_seq),
        else: data

    if Keyword.get(opts, :include_content_ref, false) and is_binary(revision.content_document_id) and
         is_binary(revision.document_revision_id) do
      Map.merge(data, %{
        content_document_id: revision.content_document_id,
        document_revision_id: revision.document_revision_id
      })
    else
      data
    end
  end

  defp by_record(record), do: from(r in FactRevision, where: r.fact_id == ^record.id)
  defp cast(value) when is_binary(value) and byte_size(value) == 36, do: UUIDv7.cast(value)
  defp cast(_), do: :error
end
