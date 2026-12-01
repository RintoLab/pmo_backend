defmodule RintoPMO.Search do
  @moduledoc """
  Finding things by what they mean rather than by what they are called.

  ## Two stages, and the second one is what decides quality

  A query is embedded, the nearest hundred rows are pulled by cosine distance,
  and a reranker reads the query against each of them and scores it properly.
  The first stage is cheap and approximate; the second is the one that is
  actually right.

  A hundred is not a round number picked for comfort. Measured on this system's
  own content, the best result after reranking sat at cosine rank 27, 25 and 56
  across three queries -- so a candidate set of twenty would have missed all
  three and fifty would have missed one. The embedding model is small
  (Qwen3-Embedding-0.6B) and its recall is correspondingly rough, which is
  exactly the situation reranking exists for. Latency is not the constraint:
  reranking a hundred candidates costs about 100ms more than reranking twenty.

  ## One type at a time

  There is no ranked search across types. Nothing merges seven KNN queries and
  claims a global top-20, because there is no need to: an agent enumerating
  tasks has `task list`, and one enumerating documents has `doc list`. Asking
  about two kinds of thing means asking twice.

  ## What matches is not always what is returned

  A search unit is whatever carries an embedding; a result is whatever a caller
  can address and open. They coincide for a task, and deliberately do not for
  the two things that are read as wholes:

    * searching `document` matches **blocks** and answers with their documents,
      because a document's content is its sections
    * searching `annotation` matches annotations **and their replies** and
      answers with the thread, because a conclusion three replies down belongs
      to the thread that produced it

  Duplicates collapse to their best-scoring member, so a document whose four
  sections all match is one result rather than four.

  ## Rows without a vector do not participate

  A row waiting to be embedded is not findable. Something written in the last
  few seconds may therefore not be there yet -- see
  `RintoPMO.Embeddings.Worker` on why that gap exists and why it is short.
  """

  use RintoPMO, :context

  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Annotations.AnnotationReply
  alias RintoPMO.Conversations.Conversation
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.Documents.Revisions
  alias RintoPMO.Documents.Scope
  alias RintoPMO.Projects.Project
  alias RintoPMO.References
  alias RintoPMO.References.Reference
  alias RintoPMO.Tasks.Task
  alias RintoPMO.Text
  alias RintoPMO.Utils

  @typedoc """
  One result, addressed the way everything else in this system addresses it.

  `uri` is the point: it is what a model pastes into a body, and what
  `RintoPMO.References.parse/1` reads back. Nothing assembles an id.
  """
  @type result :: %{
          uri: String.t(),
          type: String.t(),
          title: String.t() | nil,
          excerpt: String.t() | nil,
          document_id: UUIDv7.t() | nil,
          document_title: String.t() | nil,
          score: float(),
          archived: boolean()
        }

  @type option ::
          {:type, String.t()}
          | {:project_id, UUIDv7.t() | nil}
          | {:include_archived, boolean()}
          | {:limit, pos_integer()}
          | {:recall_limit, pos_integer()}

  defmodule Behaviour do
    @moduledoc false

    @callback search(String.t(), keyword()) ::
                {:ok, [RintoPMO.Search.result()]}
                | {:error,
                   :unsearchable_type
                   | :blank_query
                   | :recall_limit_too_large
                   | :ai_not_configured
                   | :ai_unavailable, map()}
                | {:error, term()}
  end

  @behaviour Behaviour

  @doc """
  Searches one kind of thing, best first.

  Options: `:type` (**required**), `:project_id`, `:include_archived`, `:limit`,
  `:recall_limit`.

  **`:limit` and `:recall_limit` are different questions.** `:limit` is how many
  results to hand back; `:recall_limit` is how many candidates the cosine stage
  pulls for the reranker to read, and it decides what *can* be found at all --
  a result outside the candidate set is not ranked low, it is absent. Raising
  `:limit` past `:recall_limit` therefore adds nothing, and lowering `:limit`
  saves nothing: the reranking is already done by then.

  It exists to be varied. The defaults were arrived at by running one query at
  several depths and seeing where the best result sat (see the `:recall_limit`
  configuration), and repeating that measurement should not mean editing
  configuration and restarting.

  **There is no default type.** A caller that has not said what it is looking
  for has not decided yet, and picking for it would mean quietly searching
  blocks while it believed it was searching everything -- a wrong answer that
  looks like a right one. Being made to name the type is also what keeps a
  caller correct when a new kind of thing becomes searchable.

  Answers `{:error, :unsearchable_type, _}` for a missing type, for one nothing
  is indexed under, and for one this build has never heard of. All three are
  mistakes in the request rather than empty results, and saying so beats
  answering "nothing found" to a question that could never have found anything.

  **A blank query is refused rather than treated as "everything".** Embedding an
  empty string produces a vector, and that vector has neighbours, so the
  alternative is a list of results ordered by nothing at all -- an answer that
  looks like an answer. Browsing is `GET /documents`, which is a different
  question with a different endpoint.

  A `:recall_limit` over the configured ceiling is
  `{:error, :recall_limit_too_large, _}` rather than a quiet clamp -- a caller
  comparing one depth against another has to know which depth it got.

  A search needs the inference service, so one it cannot reach is
  `{:error, :ai_not_configured, _}` when this installation has no
  `RINTO_AI_TOKEN` and `{:error, :ai_unavailable, _}` when the service itself
  answered badly or not at all.
  """
  @impl true
  @spec search(String.t(), [option()]) ::
          {:ok, [result()]}
          | {:error,
             :unsearchable_type
             | :blank_query
             | :recall_limit_too_large
             | :ai_not_configured
             | :ai_unavailable, map()}
          | {:error, term()}
  def search(query, opts \\ []) when is_binary(query) do
    type = Keyword.get(opts, :type)
    recall = recall_limit(opts)

    cond do
      String.trim(query) == "" ->
        {:error, :blank_query, %{}}

      not searchable?(type) ->
        {:error, :unsearchable_type, %{type: type, searchable: searchable_types()}}

      recall > max_recall_limit() ->
        {:error, :recall_limit_too_large, %{max: max_recall_limit(), given: recall}}

      true ->
        run(query, type, opts)
    end
  end

  @doc """
  The types `search/2` will accept.
  """
  @spec searchable_types() :: [String.t()]
  def searchable_types do
    References.types()
    |> Enum.filter(fn {_type, capabilities} -> capabilities.searchable end)
    |> Enum.map(fn {type, _capabilities} -> type end)
    |> Enum.sort()
  end

  defp searchable?(nil), do: false
  defp searchable?(type), do: type in searchable_types()

  defp run(query, type, opts) do
    with {:ok, vector} <- named(ai().embed_query(query), :embedding) do
      candidates = candidates(type, Pgvector.new(vector), opts)

      case rank(query, candidates) do
        {:ok, ranked} -> {:ok, Enum.take(ranked, Keyword.get(opts, :limit, result_limit()))}
        error -> error
      end
    end
  end

  # The inference service is not optional here: without it there is no vector to
  # search with, and no reranking -- and cosine order alone is the order that was
  # measured to be wrong. So an unreachable service is a failure with a name
  # rather than an empty list, and the name says which of the two things to go
  # and fix. Told apart the way `token_not_configured` is told apart from
  # `unauthorized`: an installation that was never given `RINTO_AI_TOKEN` is an
  # operator's oversight, a service that is down is an outage, and nobody does
  # the same thing about them.
  defp named({:error, :not_configured}, _stage), do: {:error, :ai_not_configured, %{}}

  defp named({:error, {:http, status, body}}, stage) do
    details = %{stage: stage, status: status}

    details =
      case upstream_message(body) do
        message when is_binary(message) ->
          Map.put(details, :reason, String.slice(message, 0, 500))

        _other ->
          details
      end

    {:error, :ai_unavailable, details}
  end

  defp named({:error, {:transport, reason}}, stage),
    do: {:error, :ai_unavailable, %{stage: stage, reason: inspect(reason)}}

  defp named(result, _stage), do: result

  # Keep the service's explanation without forwarding an arbitrary response
  # body (which may be a gateway page or contain the whole request).
  defp upstream_message(%{"error" => %{"message" => message}}), do: message
  defp upstream_message(%{"message" => message}), do: message
  defp upstream_message(_body), do: nil

  # Reranking is what the candidate set was gathered for, so a reranker that is
  # unavailable is a failed search rather than a chance to hand back the cosine
  # order. Cosine order is the thing measured to be wrong.
  defp rank(query, candidates) do
    with {:ok, ranked} <- score_candidates(query, candidates), do: {:ok, collapse(ranked)}
  end

  @doc false
  def score_candidates(_query, []), do: {:ok, []}

  def score_candidates(query, candidates) do
    with {:ok, rankings} <-
           named(ai().rerank(query, Enum.map(candidates, & &1.text)), :rerank) do
      {:ok,
       Enum.map(rankings, fn %{index: index, score: score} ->
         candidates |> Enum.at(index) |> Map.put(:score, score)
       end)}
    end
  end

  # A document whose four sections all match is one result, scored by its best
  # section. Rankings arrive best-first, so the first of each key wins.
  defp collapse(scored) do
    scored
    |> Enum.reduce({[], MapSet.new()}, fn candidate, {kept, seen} ->
      key = {candidate.type, candidate.key}

      if MapSet.member?(seen, key) do
        {kept, seen}
      else
        {[present(candidate) | kept], MapSet.put(seen, key)}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp present(candidate) do
    %{
      uri: References.to_uri(%Reference{type: candidate.type, key: candidate.key}),
      type: candidate.type,
      title: candidate.title,
      excerpt: excerpt(candidate.text),
      document_id: candidate.document_id,
      document_title: candidate.document_title,
      score: candidate.score,
      archived: candidate.archived
    }
  end

  # Candidates

  # `document` and `block` read the same rows and differ only in what they
  # answer with: the section that matched, or the document it is part of.
  defp candidates("block", vector, opts), do: block_candidates(vector, opts, "block")
  defp candidates("document", vector, opts), do: block_candidates(vector, opts, "document")

  defp candidates("annotation", vector, opts) do
    (annotation_candidates(vector, opts) ++ reply_candidates(vector, opts))
    |> Enum.sort_by(& &1.distance)
    |> Enum.take(recall_limit(opts))
  end

  defp candidates("task", vector, opts) do
    Task
    |> nearest(vector, opts)
    |> select([row], %{
      key: row.id,
      text: fragment("btrim(? || E'\\n\\n' || coalesce(?, ''))", row.title, row.description),
      title: row.title,
      distance: fragment("? <=> ?", row.embedding, ^vector)
    })
    |> Repo.all()
    |> Enum.map(&candidate(&1, "task"))
  end

  defp candidates("project", vector, opts) do
    Project
    |> nearest(vector, opts, :none)
    |> then(fn query ->
      if Keyword.get(opts, :include_archived, false) do
        query
      else
        where(query, [row], row.status != :archived)
      end
    end)
    |> select([row], %{
      key: row.slug,
      text: fragment("btrim(? || E'\\n\\n' || coalesce(?, ''))", row.name, row.description),
      title: row.name,
      distance: fragment("? <=> ?", row.embedding, ^vector),
      archived: fragment("? = 'archived'", row.status)
    })
    |> Repo.all()
    |> Enum.map(&candidate(&1, "project"))
  end

  defp candidates("conversation", vector, opts) do
    Conversation
    |> nearest(vector, opts, :none)
    |> then(fn query ->
      if Keyword.get(opts, :include_archived, false) do
        query
      else
        where(query, [row], is_nil(row.archived_at))
      end
    end)
    |> select([row], %{
      key: row.id,
      text: row.title,
      title: row.title,
      distance: fragment("? <=> ?", row.embedding, ^vector),
      archived: not is_nil(row.archived_at)
    })
    |> Repo.all()
    |> Enum.map(&candidate(&1, "conversation"))
  end

  # Only the current snapshot of a block is searchable, which is what the join
  # to the latest revision says. Superseded rows carry no vector anyway -- they
  # are cleared as the next revision lands -- but saying so in the query keeps
  # this correct rather than merely true today.
  #
  # Scope and the archived flag come from the document by a join rather than
  # from copies: a copy is a second place the same fact lives, and every one of
  # them has to be rewritten when the original changes.
  defp block_candidates(vector, opts, answering_as) do
    DocumentBlock
    |> where([row], not is_nil(row.embedding))
    |> join(:inner, [row], revision in subquery(Revisions.latest()),
      on: revision.id == row.revision_id
    )
    |> join(:inner, [_row, revision], document in Document,
      as: :document,
      on: document.id == revision.document_id
    )
    |> scoped(opts, :document)
    |> archived(opts)
    |> order_by([row], asc: fragment("? <=> ?", row.embedding, ^vector))
    |> limit(^recall_limit(opts))
    |> select([row, revision, document], %{
      block_id: row.block_id,
      text: row.content,
      document_id: revision.document_id,
      document_title: revision.title,
      archived: not is_nil(document.archived_at),
      distance: fragment("? <=> ?", row.embedding, ^vector)
    })
    |> Repo.all()
    |> Enum.map(fn row ->
      key = if answering_as == "block", do: row.block_id, else: row.document_id
      title = if answering_as == "block", do: Text.heading(row.text), else: row.document_title

      row
      |> Map.merge(%{key: key, title: title})
      |> candidate(answering_as)
    end)
  end

  defp annotation_candidates(vector, opts) do
    Annotation
    |> nearest(vector, opts, :none)
    |> join(:inner, [row], document in Document,
      as: :document,
      on: document.id == row.document_id
    )
    |> scoped(opts, :document)
    |> archived(opts)
    |> select([row, document], %{
      key: row.id,
      text: row.content,
      document_id: row.document_id,
      archived: not is_nil(document.archived_at),
      distance: fragment("? <=> ?", row.embedding, ^vector)
    })
    |> Repo.all()
    |> annotation_titles()
  end

  # A reply is a search unit but never a result: what a reader wants is the
  # thread it belongs to, which is what its `annotation_id` becomes here.
  defp reply_candidates(vector, opts) do
    AnnotationReply
    |> nearest(vector, opts, :none)
    |> join(:inner, [row], annotation in Annotation, on: annotation.id == row.annotation_id)
    |> join(:inner, [_row, annotation], document in Document,
      as: :document,
      on: document.id == annotation.document_id
    )
    |> scoped(opts, :document)
    |> archived(opts)
    |> select([row, annotation, document], %{
      key: annotation.id,
      text: row.content,
      document_id: annotation.document_id,
      archived: not is_nil(document.archived_at),
      distance: fragment("? <=> ?", row.embedding, ^vector)
    })
    |> Repo.all()
    |> annotation_titles()
  end

  # An annotation has no title of its own, so it is named by the document it
  # was written on.
  defp annotation_titles([]), do: []

  defp annotation_titles(rows) do
    titles = document_titles(Enum.map(rows, & &1.document_id))

    Enum.map(rows, fn row ->
      title = Map.get(titles, row.document_id)

      row
      |> Map.merge(%{title: title, document_title: title})
      |> candidate("annotation")
    end)
  end

  defp document_titles(document_ids) do
    Revisions.latest()
    |> where([revision], revision.document_id in ^Enum.uniq(document_ids))
    |> select([revision], {revision.document_id, revision.title})
    |> Repo.all()
    |> Map.new()
  end

  # A row with no vector cannot be compared to anything, so it is not a
  # candidate rather than an infinitely distant one.
  defp nearest(schema, vector, opts, on \\ :row) do
    schema
    |> where([row], not is_nil(row.embedding))
    |> scoped(opts, on)
    |> order_by([row], asc: fragment("? <=> ?", row.embedding, ^vector))
    |> limit(^recall_limit(opts))
  end

  # Whether an archived document's content counts. Written against the named
  # `:document` binding rather than a position, because the three queries that
  # use it join the document at three different depths.
  defp archived(query, opts) do
    if Keyword.get(opts, :include_archived, false) do
      query
    else
      where(query, [document: document], is_nil(document.archived_at))
    end
  end

  # Scope narrows before distance does, which is the filter that matters first:
  # finding the right thing is usually a matter of looking in the right place.
  defp scoped(query, opts, on) do
    query = if on == :document, do: Scope.apply(query, opts), else: query

    case {Keyword.get(opts, :project_id), on} do
      {nil, _on} -> query
      {_project_id, :none} -> query
      {project_id, :row} -> where(query, [row], row.project_id == ^project_id)
      {project_id, :document} -> where(query, [document: d], d.project_id == ^project_id)
    end
  end

  defp candidate(row, type) do
    %{
      type: type,
      key: Map.fetch!(row, :key),
      text: Map.get(row, :text) || "",
      title: Map.get(row, :title),
      document_id: Map.get(row, :document_id),
      document_title: Map.get(row, :document_title),
      archived: Map.get(row, :archived, false),
      distance: Map.fetch!(row, :distance)
    }
  end

  defp excerpt(text), do: Text.excerpt(text, config(:max_excerpt_chars))

  defp ai, do: Utils.module(:ai)

  # Read from the caller's options everywhere it is used, so that the depth a
  # request asked for is the depth every branch of the candidate query applies.
  defp recall_limit(opts), do: Keyword.get(opts, :recall_limit) || config(:recall_limit)

  defp max_recall_limit, do: config(:max_recall_limit)
  defp result_limit, do: config(:result_limit)

  defp config(key) do
    :rinto_pmo
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(key)
  end
end
