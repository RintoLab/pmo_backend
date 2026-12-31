defmodule RintoPMO.Cases.Deletion do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Annotations.{Annotation, AnnotationReply}

  alias RintoPMO.Cases.{
    Access,
    Case,
    Content,
    Input,
    KnowledgeTargets,
    Paging,
    Reads,
    Snapshot,
    Writes
  }

  alias RintoPMO.Documents.{DocumentLabel, DocumentRevision, RevisionEvent}
  alias RintoPMO.Knowledge.{FactRevision, Label}

  @groups %{
    "facts" => :facts,
    "habits" => :habits,
    "labels" => :labels,
    "document_labels" => :document_labels
  }
  @unexpected [
    {"tasks", :document_id},
    {"task_document_entries", :document_id},
    {"document_change_snapshots", :document_id},
    {"document_working_copies", :document_id},
    {"document_pending_resolutions", :document_id},
    {"requirements", :document_id},
    {"facts", :document_id},
    {"fact_revisions", :content_document_id}
  ]

  def impact(access, id, attrs) do
    with :ok <- human(access),
         {:ok, id} <- Input.id(id, :id),
         {:ok, include_doc_labels} <- validate_page(attrs) do
      Snapshot.read(fn -> read_impact(id, attrs, include_doc_labels) end)
    end
  end

  defp validate_page(attrs) do
    with :ok <- Input.keys(attrs, ~w(group cursor expected_impact include_document_labels)),
         {:ok, include_doc_labels} <- parse_include_document_labels(attrs) do
      page_attrs = Map.delete(attrs, "include_document_labels")

      case page_attrs do
        %{"group" => "document_labels"} when not include_doc_labels ->
          Input.invalid(:group, "requires include_document_labels=true")

        %{"group" => group, "cursor" => cursor, "expected_impact" => expected}
        when is_map_key(@groups, group) and is_binary(cursor) and is_binary(expected) ->
          {:ok, include_doc_labels}

        empty when map_size(empty) == 0 ->
          {:ok, include_doc_labels}

        _ ->
          Input.invalid(:cursor, "provide group, cursor and expected_impact together")
      end
    end
  end

  defp parse_include_document_labels(attrs) do
    case Map.fetch(attrs, "include_document_labels") do
      :error -> {:ok, false}
      {:ok, "true"} -> {:ok, true}
      {:ok, _} -> Input.invalid(:include_document_labels, "must be true when provided")
    end
  end

  defp read_impact(id, attrs, include_doc_labels) do
    with %Case{} = record <- Repo.get(Case, id),
         {:ok, head} <- Content.head(record.document_id),
         discussion = discussion_counts(record.document_id),
         doc_labels = document_labels_for(record.document_id),
         doc_label_ids = Enum.map(doc_labels, & &1.id),
         :ok <- check_document_labels_scope(doc_label_ids, include_doc_labels),
         version = version(record, head, discussion, doc_label_ids),
         :ok <- match_version(version, Map.get(attrs, "expected_impact", version)),
         {:ok, groups} <- collect_groups(id, doc_labels, include_doc_labels) do
      impact_page(record, head, version, attrs, groups, discussion)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp impact_page(
         record,
         _head,
         version,
         %{"group" => group, "cursor" => cursor},
         groups,
         _discussion
       ) do
    scope = Paging.fingerprint({:impact, version, group})

    with {:ok, [after_id]} <- Paging.cursor(cursor, scope),
         {:ok, after_id} <- Input.id(after_id, :cursor),
         rows when is_list(rows) <- continuation(Map.fetch!(groups, @groups[group]), after_id) do
      {items, cursor} = Paging.page(rows, 20, scope, &[&1.id])

      {:ok,
       %{id: record.id, group: group, impact_version: version, items: items, next_cursor: cursor}}
    else
      _ -> Paging.invalid_cursor()
    end
  end

  defp impact_page(record, head, version, _attrs, groups, {annotations, replies, attachment_refs}) do
    counts =
      groups
      |> Map.new(fn {k, items} -> {k, length(items)} end)
      |> Map.merge(%{
        annotations: annotations,
        annotation_replies: replies,
        attachment_references: attachment_refs
      })

    pages =
      Map.new(groups, fn {k, items} ->
        {items, cursor} =
          Paging.page(
            items,
            20,
            Paging.fingerprint({:impact, version, Atom.to_string(k)}),
            &[&1.id]
          )

        {k, %{items: items, next_cursor: cursor}}
      end)

    [title | _] = head.blocks

    revision_count =
      Repo.aggregate(
        from(r in DocumentRevision, where: r.document_id == ^record.document_id),
        :count
      )

    {:ok,
     %{
       id: record.id,
       title: title.content,
       pending_delete: record.pending_delete,
       revision_id: head.id,
       impact_version: version,
       revision_count: revision_count,
       counts: counts,
       groups: pages
     }}
  end

  defp continuation(rows, id) do
    case Enum.drop_while(rows, &(&1.id != id)) do
      [_ | rest] -> rest
      [] -> :error
    end
  end

  defp collect_groups(id, doc_labels, include_doc_labels) do
    with {:ok, facts} <- impact_targets(id, :fact), {:ok, habits} <- impact_targets(id, :habit) do
      labels = Map.get(Reads.labels_for([id]), id, []) |> Enum.sort_by(& &1.id)
      base = %{facts: facts, habits: habits, labels: labels}

      groups =
        if include_doc_labels,
          do: Map.put(base, :document_labels, doc_labels),
          else: base

      {:ok, groups}
    end
  end

  defp document_labels_for(document_id) do
    from(dl in DocumentLabel,
      join: l in Label,
      on: l.id == dl.label_id,
      where: dl.document_id == ^document_id,
      order_by: [asc: dl.label_id],
      select: l
    )
    |> Repo.all()
    |> Enum.map(&Label.view/1)
  end

  defp document_label_ids(document_id) do
    from(dl in DocumentLabel,
      where: dl.document_id == ^document_id,
      order_by: [asc: dl.label_id],
      select: dl.label_id
    )
    |> Repo.all()
  end

  defp check_document_labels_scope([_ | _], false),
    do: {:error, :deletion_impact_upgrade_required}

  defp check_document_labels_scope(_, _), do: :ok

  defp impact_targets(id, type) do
    linked = KnowledgeTargets.linked(id, type)
    ids = Enum.map(linked, & &1.id)

    revisions =
      from(r in FactRevision,
        where: r.fact_id in ^ids,
        order_by: [desc: r.id],
        select:
          struct(r, [
            :id,
            :fact_id,
            :status,
            :subject,
            :statement,
            :applies_to,
            :evidence,
            :content_document_id,
            :document_revision_id
          ])
      )
      |> Repo.all()
      |> Enum.group_by(& &1.fact_id)

    with {:ok, pairs} <- select_impact_revisions(linked, revisions),
         {:ok, resolved} <- KnowledgeTargets.impact_titles(pairs) do
      {:ok,
       Enum.map(resolved, fn {fact, revision, title} ->
         %{id: fact.id, subject: impact_subject(title), status: revision.status}
       end)}
    end
  end

  defp select_impact_revisions(linked, revisions) do
    Enum.reduce_while(linked, {:ok, []}, fn fact, {:ok, acc} ->
      fact_revs = Map.get(revisions, fact.id, [])

      selected =
        case fact.current_revision_id || fact.pending_revision_id do
          nil -> List.first(fact_revs)
          rid -> Enum.find(fact_revs, &(&1.id == rid))
        end

      case selected do
        %FactRevision{} = revision -> {:cont, {:ok, [{fact, revision} | acc]}}
        nil -> {:halt, {:error, :case_content_unavailable}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp impact_subject(nil), do: nil
  defp impact_subject(subject), do: if(String.trim(subject) == "", do: nil, else: subject)

  def delete(access, id, expected, opts \\ []) do
    include_doc_labels = Keyword.get(opts, :include_document_labels, false)

    with :ok <- human(access),
         {:ok, id} <- Input.id(id, :id),
         :ok <- validate_version(expected) do
      Repo.transact(fn -> delete_locked(id, expected, include_doc_labels) end)
    end
  rescue
    error in Ecto.ConstraintError ->
      if error.type == :foreign_key,
        do: {:error, :case_content_unavailable},
        else: reraise(error, __STACKTRACE__)

    error in Postgrex.Error ->
      if error.postgres &&
           error.postgres.code in [
             :foreign_key_violation,
             :lock_not_available,
             :deadlock_detected
           ],
         do: {:error, :case_content_unavailable},
         else: reraise(error, __STACKTRACE__)
  end

  defp delete_locked(id, expected, include_doc_labels) do
    with {:ok, record} <- Content.lock_case(id),
         {:ok, document} <- Content.lock_document(record),
         {:ok, head} <- Content.head(document.id),
         discussion = discussion_counts(document.id),
         doc_label_ids = document_label_ids(document.id),
         :ok <- check_document_labels_scope(doc_label_ids, include_doc_labels),
         :ok <- match_version(version(record, head, discussion, doc_label_ids), expected),
         :ok <- assert_no_unexpected_owners(document.id) do
      raw_doc_id = Ecto.UUID.dump!(document.id)

      # Strict reverse FK order:
      # 0. document_labels (explicit cleanup of this Case's dedicated document bindings)
      # 1. dedicated_attachment_references (RESTRICT on revisions/annotations/replies)
      # 2. annotations (cascades annotation_replies & clears confirmed_by_revision_id)
      # 3. revision_events & mark receipts
      # 4. case record & dedicated document
      Repo.delete_all(from dl in DocumentLabel, where: dl.document_id == ^document.id)

      Repo.delete_all(
        from x in "dedicated_attachment_references", where: x.document_id == ^raw_doc_id
      )

      Repo.delete_all(from a in Annotation, where: a.document_id == ^document.id)

      # The parent_revision_id event FK is NO ACTION; remove only the
      # owned event closure before deleting the dedicated parent.
      revisions = from r in DocumentRevision, where: r.document_id == ^document.id, select: r.id

      Repo.delete_all(
        from e in RevisionEvent,
          where: e.document_id == ^document.id and e.revision_id in subquery(revisions)
      )

      Writes.delete_mark_receipts(record.id)

      with {:ok, _} <- Repo.delete(record), {:ok, _} <- Repo.delete(document), do: {:ok, :deleted}
    end
  end

  defp discussion_counts(document_id) do
    raw_doc_id = Ecto.UUID.dump!(document_id)

    annotations =
      Repo.aggregate(from(a in Annotation, where: a.document_id == ^document_id), :count)

    replies =
      Repo.aggregate(
        from(r in AnnotationReply,
          join: a in Annotation,
          on: r.annotation_id == a.id,
          where: a.document_id == ^document_id
        ),
        :count
      )

    attachment_refs =
      Repo.aggregate(
        from(x in "dedicated_attachment_references", where: x.document_id == ^raw_doc_id),
        :count
      )

    {annotations, replies, attachment_refs}
  end

  defp assert_no_unexpected_owners(document_id) do
    {_, raw} = Ecto.UUID.dump(document_id)

    if Enum.any?(@unexpected, fn {table, key} ->
         Repo.exists?(from row in table, where: field(row, ^key) == ^raw)
       end) do
      {:error, :case_content_unavailable}
    else
      :ok
    end
  end

  defp version(record, head, discussion, doc_label_ids),
    do:
      Paging.fingerprint(
        {record.id, head.id, record.pending_delete,
         DateTime.to_unix(record.updated_at, :microsecond), discussion, doc_label_ids}
      )

  defp validate_version(value) when is_binary(value) and byte_size(value) == 43 do
    if match?({:ok, <<_::256>>}, Base.url_decode64(value, padding: false)),
      do: :ok,
      else: Input.invalid(:expected_impact, "must be a deletion impact version")
  end

  defp validate_version(_),
    do: Input.invalid(:expected_impact, "must be a deletion impact version")

  defp match_version(version, version), do: :ok
  defp match_version(_, _), do: {:error, :case_impact_changed}
  defp human(access), do: if(Access.human?(access), do: :ok, else: {:error, :forbidden})
end
