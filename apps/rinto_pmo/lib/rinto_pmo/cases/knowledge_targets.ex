defmodule RintoPMO.Cases.KnowledgeTargets do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Cases.{Access, FactLink}
  alias RintoPMO.Documents.{ContentBlocks, Document, DocumentBlock, DocumentRevision}
  alias RintoPMO.Knowledge.{Content, Fact, FactRevision}

  @fields [
    :id,
    :fact_id,
    :status,
    :subject,
    :applies_to,
    :statement,
    :evidence,
    :habit_content_seq,
    :content_document_id,
    :document_revision_id
  ]

  def lock(target_id, type) do
    case Repo.one(from f in Fact, where: f.id == ^target_id, lock: "FOR UPDATE") do
      %Fact{type: ^type} = fact -> {:ok, fact}
      _ -> {:error, :not_found}
    end
  end

  def allow_change(access, fact, desired) do
    case selection(access, fact) do
      {:selected, rid, status} -> verify(fact, rid, status)
      :historical -> allow_historical(fact, desired)
      :hidden -> {:error, :not_found}
    end
  end

  defp verify(fact, rid, status) do
    case Repo.get_by(FactRevision, id: rid, fact_id: fact.id, status: status) do
      nil ->
        {:error, :case_content_unavailable}

      revision ->
        case Content.resolve(Repo, fact, revision) do
          {:ok, _} -> :ok
          {:error, _} -> {:error, :case_content_unavailable}
        end
    end
  end

  defp allow_historical(fact, desired) do
    history =
      from r in FactRevision,
        where:
          r.fact_id == ^fact.id and (^(not is_nil(fact.archived_at)) or r.status == :rejected)

    cond do
      not Repo.exists?(history) -> {:error, :not_found}
      desired -> {:error, :case_knowledge_conflict}
      true -> :ok
    end
  end

  def preload(access, case_id, type) do
    facts = linked(case_id, type)
    selected = Enum.flat_map(facts, &chosen(access, &1))
    ids = Enum.map(selected, fn {_, rid, _} -> rid end)

    revisions =
      from(r in FactRevision, where: r.id in ^ids, select: struct(r, ^@fields))
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    physical = batch_physical(selected, revisions)

    Enum.reduce_while(selected, {:ok, []}, &collect(&1, &2, revisions, physical))
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  def impact_titles(pairs) do
    physical = batch_title_blocks(pairs)

    Enum.reduce_while(pairs, {:ok, []}, fn {fact, revision}, {:ok, acc} ->
      case resolve_impact_title(fact, revision, physical) do
        {:ok, title} -> {:cont, {:ok, [{fact, revision, title} | acc]}}
        :error -> {:halt, {:error, :case_content_unavailable}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  def linked(case_id, type) do
    Repo.all(
      from f in Fact.of_type(type),
        join: l in FactLink,
        on: l.fact_id == f.id,
        where: l.case_id == ^case_id,
        order_by: f.id
    )
  end

  defp chosen(access, fact) do
    case selection(access, fact) do
      {:selected, id, status} -> [{fact, id, status}]
      _ -> []
    end
  end

  defp selection(_, %Fact{archived_at: archived}) when not is_nil(archived), do: :historical

  defp selection(_, %Fact{current_revision_id: id}) when not is_nil(id),
    do: {:selected, id, :confirmed}

  defp selection(access, %Fact{pending_revision_id: id, type: type}) when not is_nil(id) do
    if Access.candidate?(access, type), do: {:selected, id, :pending}, else: :hidden
  end

  defp selection(_, _), do: :historical

  defp batch_physical(selected, revisions) do
    doc_rev_ids =
      for {fact, rid, _} <- selected,
          fact.content_source == :dedicated,
          is_binary(fact.document_id),
          %FactRevision{content_document_id: doc_id, document_revision_id: doc_rev_id} <-
            [revisions[rid]],
          doc_id == fact.document_id and is_binary(doc_rev_id),
          uniq: true,
          do: doc_rev_id

    if doc_rev_ids == [] do
      %{}
    else
      ordered = from(b in DocumentBlock, order_by: b.position)

      from(v in DocumentRevision,
        join: d in Document,
        on: d.id == v.document_id and not d.is_native and d.content_format == :blocks_v2,
        where: v.id in ^doc_rev_ids,
        preload: [blocks: ^ordered]
      )
      |> Repo.all()
      |> Map.new(&{{&1.document_id, &1.id}, &1})
    end
  end

  defp batch_title_blocks(pairs) do
    doc_rev_ids =
      for {%Fact{content_source: :dedicated, document_id: doc_id},
           %FactRevision{content_document_id: doc_id, document_revision_id: doc_rev_id}} <- pairs,
          is_binary(doc_id) and is_binary(doc_rev_id),
          uniq: true,
          do: doc_rev_id

    if doc_rev_ids == [] do
      %{}
    else
      from(b in DocumentBlock,
        join: v in DocumentRevision,
        on: v.id == b.revision_id,
        join: d in Document,
        on: d.id == v.document_id and not d.is_native and d.content_format == :blocks_v2,
        where: v.id in ^doc_rev_ids and b.position == 0 and b.role == :title,
        select: {{v.document_id, v.id}, b.content}
      )
      |> Repo.all()
      |> Map.new()
    end
  end

  defp collect({fact, id, status}, {:ok, acc}, revisions, physical) do
    case revisions[id] do
      %FactRevision{fact_id: fact_id, status: ^status} = revision when fact_id == fact.id ->
        case project(fact, revision, physical) do
          {:ok, row} -> {:cont, {:ok, [row | acc]}}
          :error -> {:halt, {:error, :case_content_unavailable}}
        end

      _ ->
        {:halt, {:error, :case_content_unavailable}}
    end
  end

  defp project(
         %Fact{content_source: :dedicated, document_id: doc_id} = fact,
         %FactRevision{
           content_document_id: doc_id,
           document_revision_id: doc_rev_id,
           subject: nil,
           statement: nil,
           applies_to: nil,
           evidence: nil
         } = revision,
         physical
       )
       when is_binary(doc_id) and is_binary(doc_rev_id) do
    case physical[{doc_id, doc_rev_id}] do
      %DocumentRevision{blocks: [%{position: 0, role: :title} | body] = blocks} ->
        if Enum.all?(body, &(&1.role == :body)) do
          {title, markdown} = ContentBlocks.title_and_markdown(blocks)

          value = %{
            id: fact.id,
            type: fact.type,
            revision_id: revision.id,
            status: revision.status,
            content_source: :dedicated,
            title: title,
            markdown: markdown
          }

          {:ok, put_content_seq(value, fact, revision)}
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp project(
         %Fact{content_source: :legacy, document_id: nil} = fact,
         %FactRevision{
           content_document_id: nil,
           document_revision_id: nil,
           subject: subject,
           statement: statement
         } = revision,
         _physical
       )
       when is_binary(subject) and is_binary(statement) do
    value =
      revision
      |> Map.take([:status, :subject, :applies_to, :statement, :evidence])
      |> Map.merge(%{
        id: fact.id,
        revision_id: revision.id,
        type: fact.type,
        content_source: :legacy
      })

    {:ok, put_content_seq(value, fact, revision)}
  end

  defp project(_, _, _), do: :error

  defp resolve_impact_title(
         %Fact{content_source: :dedicated, document_id: doc_id},
         %FactRevision{
           content_document_id: doc_id,
           document_revision_id: doc_rev_id,
           subject: nil,
           statement: nil,
           applies_to: nil,
           evidence: nil
         },
         physical
       )
       when is_binary(doc_id) and is_binary(doc_rev_id) do
    case Map.fetch(physical, {doc_id, doc_rev_id}) do
      {:ok, title} when is_binary(title) -> {:ok, title}
      _ -> :error
    end
  end

  defp resolve_impact_title(
         %Fact{content_source: :legacy, document_id: nil},
         %FactRevision{
           content_document_id: nil,
           document_revision_id: nil,
           subject: subject,
           statement: statement
         },
         _physical
       )
       when is_binary(subject) and is_binary(statement),
       do: {:ok, subject}

  defp resolve_impact_title(_, _, _), do: :error

  defp put_content_seq(value, %Fact{type: :habit}, revision),
    do: Map.put(value, :content_seq, revision.habit_content_seq)

  defp put_content_seq(value, _fact, _revision), do: value
end
