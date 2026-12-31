defmodule RintoPMO.Documents.NativeProposals do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Documents.{ChangeCache, ChangeSnapshot, NativeDrafts, NativeSelection, Scope}
  alias RintoPMO.References.Guard
  alias RintoPMO.Repo

  def review(document_id, actor, filter \\ %{}) do
    with :ok <- Scope.require_owner(actor) do
      review_granted(document_id, filter)
    end
  end

  @doc false
  def review_granted(document_id, filter) do
    Repo.transact(&review_locked(&1, document_id, filter)) |> Guard.unwrap_error()
  end

  defp review_locked(repo, document_id, filter) do
    with {:ok, document, head} <- Scope.locked_head(repo, document_id, :read),
         :ok <- native(document) do
      review_locked_document(repo, document, head, filter)
    end
  end

  @doc """
  Host-agnostic proposal review kernel. Caller holds authorization and a read
  or write lock on `document`.
  """
  def review_locked_document(repo, document, head, filter \\ %{}) do
    with {:ok, drafts} <- NativeDrafts.live(repo, document, head) do
      {:ok, review_state(document, head, drafts, filter)}
    end
  end

  defp review_state(document, head, drafts, filter) do
    changes =
      if Scope.effective_mode(document) == :manual, do: candidates(drafts), else: []

    proposals =
      document.id
      |> ChangeCache.assign(head.id, changes)
      |> Enum.map(&elem(&1, 0))
      |> format_proposals(filter)

    blockers = Enum.map(Enum.reject(drafts, &NativeDrafts.clean?/1), &NativeDrafts.blocker/1)

    %{
      proposals: proposals,
      meta:
        Map.merge(scope_meta(document), %{
          current_revision_id: head.id,
          document_id: document.id,
          content_format: document.content_format,
          scope_binding_id: document.scope_binding_id,
          publish_mode: mode(document),
          proposal_count: Enum.sum_by(blockers, & &1.proposal_count),
          pending_count: Enum.sum_by(blockers, & &1.pending_count),
          blockers: blockers
        })
    }
  end

  defp format_proposals(snapshots, filter) do
    for s <- snapshots, is_nil(filter[:actor_id]) or s.actor_id == filter[:actor_id] do
      conflicts =
        for other <- snapshots,
            other.actor_id != s.actor_id and NativeSelection.conflicting?(s.change, other.change),
            do: other.id

      s |> ChangeSnapshot.view() |> Map.put("conflicting_proposal_ids", conflicts)
    end
  end

  defp scope_meta(document) do
    case Scope.ownership(document) do
      :native ->
        %{scope: :native}

      :dedicated ->
        %{scope: :dedicated}

      :requirement ->
        %{scope: :requirement, requirement_id: document.requirement_id, status: document.status}
    end
  end

  defp native(%{is_native: true, content_format: :blocks_v2}), do: :ok
  defp native(%{is_native: true, requirement_id: id}) when not is_nil(id), do: :ok
  defp native(_document), do: {:error, {:not_found, %{}}}

  defp mode(document), do: Atom.to_string(Scope.effective_mode(document))

  defp candidates(drafts) do
    for %{copy: copy, changes: changes} <- drafts, change <- changes do
      {copy.actor_id, change, copy.id, copy.version}
    end
  end

  def select(repo, document, head, drafts, ids) do
    cached = Map.new(ids, &{&1, cached(document.id, &1)})

    persisted =
      repo.all(from s in ChangeSnapshot, where: s.document_id == ^document.id and s.id in ^ids)

    by_id = Map.merge(cached, Map.new(persisted, &{&1.id, &1}))
    selected = Enum.map(ids, &Map.get(by_id, &1))

    current = Enum.with_index(candidates(drafts)) |> Map.new()
    verify_selected(Enum.zip(ids, selected), head, current)
  end

  defp cached(document_id, id) do
    case ChangeCache.fetch(document_id, id) do
      {snapshot, _dirty} -> snapshot
      nil -> nil
    end
  end

  defp verify_selected(pairs, head, current) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn {id, snapshot}, {:ok, found} ->
      case current_index(snapshot, head, current) do
        {:ok, index} -> store_selected(found, index, snapshot)
        :error -> {:halt, {:error, {:proposal_expired, %{proposal_id: id}}}}
      end
    end)
    |> case do
      {:ok, by_order} -> {:ok, by_order |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))}
      error -> error
    end
  end

  defp current_index(
         %ChangeSnapshot{base_revision_id: base, published_revision_id: nil} = snapshot,
         %{id: base},
         current
       ),
       do:
         Map.fetch(
           current,
           {snapshot.actor_id, snapshot.change, snapshot.source_copy_id,
            snapshot.source_copy_version}
         )

  defp current_index(_snapshot, _head, _current), do: :error

  defp store_selected(found, index, snapshot) do
    if Map.has_key?(found, index),
      do: {:halt, {:error, {:validation_error, %{proposal_ids: ["duplicate change"]}}}},
      else: {:cont, {:ok, Map.put(found, index, snapshot)}}
  end

  # Resolving a cache entry is just a hint. A new pin is only possible after
  # checking the active source copy under a lock on the real parent document.
  def pin_active(repo, snapshot) do
    with {:ok, active} <- visible(repo, snapshot), do: freeze(repo, active)
  end

  def visible(repo, snapshot) do
    with {:ok, document, head} <- Scope.locked_head(repo, snapshot.document_id, :read),
         :ok <- native(document) do
      case repo.get_by(ChangeSnapshot, id: snapshot.id, document_id: document.id) do
        %ChangeSnapshot{} = fixed -> {:ok, fixed}
        nil -> verify_live(repo, document, head, snapshot.id)
      end
    end
  end

  defp verify_live(repo, document, head, id) do
    with :manual <- Scope.effective_mode(document),
         {:ok, drafts} <- NativeDrafts.live(repo, document, head),
         {:ok, [snapshot]} <- select(repo, document, head, drafts, [id]) do
      {:ok, snapshot}
    else
      mode when is_atom(mode) -> {:error, {:proposal_expired, %{proposal_id: id}}}
      error -> error
    end
  end

  def freeze(repo, %ChangeSnapshot{inserted_at: nil} = snapshot) do
    ChangeCache.mark_dirty(snapshot.document_id, snapshot.id)

    with {:ok, _} <- repo.insert(snapshot, on_conflict: :nothing, conflict_target: :id) do
      {:ok, repo.get!(ChangeSnapshot, snapshot.id)}
    end
  end

  def freeze(_repo, snapshot), do: {:ok, snapshot}
end
