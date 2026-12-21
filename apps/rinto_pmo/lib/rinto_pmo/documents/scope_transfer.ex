defmodule RintoPMO.Documents.ScopeTransfer do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Actors.Actor

  alias RintoPMO.Documents.{
    ContentBlocks,
    Document,
    DocumentLabel,
    NativeDrafts,
    Scope,
    WorkingCopy
  }

  alias RintoPMO.References.Guard
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Tasks.{DocumentEntry, Task}

  # The entry point has already checked the caller's classify action. This
  # transition has no authority to alter requirement lifecycle or task state.
  def perform(id, %Actor{enabled: true, archived_at: nil}, attrs) do
    Repo.transact(fn repo ->
      with {:ok, document, head} <- Scope.locked_head(repo, id, :write),
           :ok <- Scope.verify_transfer_binding(document, attrs),
           :ok <- check_preconditions(document, head, attrs),
           {:ok, target} <- target(repo, document, attrs),
           :ok <- safe_transition(repo, document, head, target),
           {:ok, updated} <- change_scope(repo, document, target, attrs),
           :ok <- retire_empty_copies(repo, document, updated, head) do
        {:ok, %{updated | latest_revision: head}}
      end
    end)
    |> Guard.unwrap_error()
  end

  def perform(_id, _actor, _attrs), do: {:error, :forbidden, %{}}

  defp check_preconditions(document, head, attrs) do
    with :ok <- check_mode(Scope.effective_mode(document), attrs),
         :ok <- check_head(head, attrs) do
      check_status(document, attrs)
    end
  end

  defp check_mode(:read_only, _attrs), do: {:error, {:document_read_only, %{}}}

  defp check_mode(mode, attrs) do
    if attrs["expected_mode"] == Atom.to_string(mode),
      do: :ok,
      else: {:error, {:publish_mode_conflict, %{publish_mode: mode}}}
  end

  defp check_head(head, attrs) do
    case Map.fetch(attrs, "base_revision_id") do
      {:ok, id} when id == head.id -> :ok
      {:ok, _} -> {:error, {:stale_document, %{current_revision_id: head.id}}}
      :error -> {:error, {:intent_required, %{missing: ["base_revision_id"]}}}
    end
  end

  defp check_status(%{requirement_id: nil}, attrs) do
    if Map.fetch(attrs, "expected_requirement_id") == {:ok, nil},
      do: :ok,
      else:
        invalid(:expected_requirement_id, "must be explicitly null for an independent document")
  end

  defp check_status(document, attrs) do
    expected = Atom.to_string(document.status)

    case Map.fetch(attrs, "expected_status") do
      {:ok, ^expected} ->
        :ok

      {:ok, _} ->
        {:error,
         {:publish_mode_conflict,
          %{status: document.status, publish_mode: Scope.effective_mode(document)}}}

      :error ->
        {:error, {:intent_required, %{missing: ["expected_status"]}}}
    end
  end

  defp target(_repo, _document, %{"requirement_id" => nil}), do: {:ok, nil}

  defp target(repo, _document, %{"requirement_id" => id}) when is_binary(id) do
    with {:ok, id} <- UUIDv7.cast(id),
         %Requirement{archived_at: nil} <-
           repo.one(from r in Requirement, where: r.id == ^id, lock: "FOR SHARE") do
      {:ok, id}
    else
      _ -> invalid(:requirement_id, "must name an active requirement")
    end
  end

  defp target(_repo, %{requirement_id: id}, %{"kind" => _} = attrs)
       when not is_nil(id) and not is_map_key(attrs, "requirement_id"),
       do: {:ok, id}

  defp target(_repo, _document, _attrs),
    do: invalid(:requirement_id, "must be an explicit requirement UUID or null")

  defp safe_transition(_repo, %{requirement_id: same}, _head, same), do: :ok

  defp safe_transition(_repo, %{content_format: :legacy}, _head, nil),
    do: invalid(:requirement_id, "cannot prove a lossless transfer of the legacy content chain")

  defp safe_transition(repo, %{requirement_id: nil, locked: false} = document, head, target)
       when not is_nil(target) do
    with :ok <- clean(repo, document, head),
         :ok <- unconsumed(repo, document.id),
         do: requirement_title(head)
  end

  defp safe_transition(_repo, %{requirement_id: nil}, _head, _target),
    do: {:error, {:publish_mode_conflict, %{publish_mode: "manual"}}}

  defp safe_transition(repo, document, head, _target) do
    with :ok <- clean(repo, document, head), do: unconsumed(repo, document.id)
  end

  defp unconsumed(repo, id) do
    if consumed?(repo, id),
      do: invalid(:requirement_id, "a document already used for tasks cannot be transferred"),
      else: :ok
  end

  defp requirement_title(head) do
    {title, _markdown} = ContentBlocks.title_and_markdown(head.blocks)

    if String.trim(title) == "",
      do: invalid(:title, "a requirement document needs a title"),
      else: :ok
  end

  defp clean(repo, document, head) do
    case NativeDrafts.blockers(repo, document, head) do
      {:ok, []} -> :ok
      {:ok, _} -> {:error, {:unpublished_changes, %{current_revision_id: head.id}}}
      error -> error
    end
  end

  defp consumed?(repo, id) do
    repo.exists?(from d in DocumentEntry, where: d.document_id == ^id) or
      repo.exists?(from t in Task, where: t.document_id == ^id)
  end

  defp change_scope(repo, %Document{requirement_id: same} = document, same, %{"kind" => kind})
       when not is_nil(same),
       do: document |> Document.metadata_changeset(%{"kind" => kind}) |> repo.update()

  defp change_scope(_repo, %Document{requirement_id: same} = document, same, _attrs),
    do: {:ok, document}

  defp change_scope(repo, document, nil, _attrs) do
    document
    |> Ecto.Changeset.change(
      requirement_id: nil,
      scope_binding_id: UUIDv7.generate(),
      status: nil,
      kind: nil,
      locked: document.status == :formal
    )
    |> repo.update()
  end

  defp change_scope(repo, document, target, attrs) do
    document
    |> Document.metadata_changeset(%{
      "requirement_id" => target,
      "kind" => Map.get(attrs, "kind", document.kind || :general)
    })
    |> Ecto.Changeset.change(
      scope_binding_id: UUIDv7.generate(),
      status: document.status || :draft,
      locked: nil,
      category_id: nil
    )
    |> repo.update()
    |> clear_independent_labels(repo, document.requirement_id)
  end

  defp clear_independent_labels({:ok, document}, repo, nil) do
    repo.delete_all(from l in DocumentLabel, where: l.document_id == ^document.id)
    {:ok, document}
  end

  defp clear_independent_labels(result, _repo, _source), do: result

  defp retire_empty_copies(_repo, %{requirement_id: id}, %{requirement_id: id}, _head), do: :ok

  defp retire_empty_copies(repo, document, _updated, head) do
    repo.delete_all(
      from c in WorkingCopy,
        where: c.document_id == ^document.id and c.base_revision_id == ^head.id
    )

    :ok
  end

  defp invalid(field, reason), do: {:error, {:validation_error, %{field => [reason]}}}
end
