defmodule RintoPMO.Documents.Scope do
  @moduledoc "Document purpose and requirement scope, shared by browsing and semantic recall."
  import Ecto.Query
  alias RintoPMO.Actors
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.{Document, Revisions}
  alias RintoPMO.References.Guard
  alias RintoPMO.Repo

  @doc "Classifies the persisted ownership, not the request's preferred projection."
  def ownership(%Document{is_native: false}), do: :dedicated
  def ownership(%Document{requirement_id: id}) when not is_nil(id), do: :requirement
  def ownership(%Document{content_format: :blocks_v2}), do: :native

  @doc "Fetch a real visible native parent and its published head in the caller's transaction."
  def locked_head(repo, id, lock) do
    with {:ok, document} <- lock_parent(repo, id, lock),
         head when not is_nil(head) <-
           repo.one(from r in Revisions.latest(), where: r.document_id == ^id, preload: [:blocks]) do
      {:ok, document, head}
    else
      _ -> {:error, {:not_found, %{}}}
    end
  end

  @doc "Kernel helper: fetch and lock any document by primary key regardless of is_native."
  def locked_any_head(repo, id, lock) do
    with {:ok, document} <- lock_any_document(repo, id, lock),
         head when not is_nil(head) <-
           repo.one(from r in Revisions.latest(), where: r.document_id == ^id, preload: [:blocks]) do
      {:ok, document, head}
    else
      _ -> {:error, {:not_found, %{}}}
    end
  end

  @doc false
  def lock_parent(repo, id, mode) do
    true = repo.in_transaction?()
    query = from(d in Document, where: d.id == ^id and d.is_native)
    lock_document_query(repo, query, mode)
  end

  @doc false
  def lock_any_document(repo, id, mode) do
    true = repo.in_transaction?()
    query = from(d in Document, where: d.id == ^id)
    lock_document_query(repo, query, mode)
  end

  defp lock_document_query(repo, query, mode) do
    query =
      case mode do
        :read -> lock(query, "FOR SHARE")
        :write -> lock(query, "FOR UPDATE")
        :try_read -> lock(query, "FOR SHARE SKIP LOCKED")
      end

    case repo.one(query) do
      %Document{} = document -> {:ok, document}
      nil -> {:error, {:not_found, %{}}}
    end
  end

  def require_owner(%Actor{id: id, enabled: true, archived_at: nil}) do
    case Actors.get_owner() do
      %Actor{id: ^id, enabled: true, archived_at: nil} -> :ok
      _ -> {:error, :forbidden, %{}}
    end
  end

  def require_owner(_), do: {:error, :forbidden, %{}}

  @doc "Keep a legacy business action inside a checked requirement/head lock."
  def requirement_action(id, actor, attrs, action) do
    with :ok <- require_owner(actor) do
      Repo.transact(&call_requirement_action(&1, id, attrs, action)) |> Guard.unwrap_error()
    end
  end

  defp call_requirement_action(repo, id, attrs, action) do
    with {:ok, document, head} <- locked_head(repo, id, :write),
         :ok <- verify_binding(document, attrs),
         :ok <- require_live_requirement(document),
         :ok <- requirement_head(head, attrs) do
      case action.(%{document | latest_revision: head}) do
        {:error, code, details} -> {:error, {code, details}}
        result -> result
      end
    end
  end

  defp require_live_requirement(%Document{requirement_id: id, archived_at: nil, status: status})
       when not is_nil(id) and status in [:draft, :formal], do: :ok

  defp require_live_requirement(_), do: {:error, {:document_read_only, %{}}}

  defp requirement_head(head, attrs) do
    case Map.fetch(attrs, "base_revision_id") do
      {:ok, id} when id == head.id -> :ok
      {:ok, _} -> {:error, {:stale_document, %{current_revision_id: head.id}}}
      :error -> {:error, {:intent_required, %{missing: ["base_revision_id"]}}}
    end
  end

  def effective_mode(%Document{archived_at: timestamp}) when not is_nil(timestamp), do: :read_only

  def effective_mode(%Document{requirement_id: req, status: :draft}) when not is_nil(req),
    do: :direct

  def effective_mode(%Document{requirement_id: req, status: :formal}) when not is_nil(req),
    do: :manual

  def effective_mode(%Document{
        content_format: :blocks_v2,
        is_native: true,
        requirement_id: nil,
        locked: false
      }),
      do: :direct

  def effective_mode(%Document{
        content_format: :blocks_v2,
        is_native: true,
        requirement_id: nil,
        locked: true
      }),
      do: :manual

  def effective_mode(%Document{
        content_format: :blocks_v2,
        is_native: false,
        locked: false
      }),
      do: :direct

  def effective_mode(%Document{
        content_format: :blocks_v2,
        is_native: false,
        locked: true
      }),
      do: :manual

  def effective_mode(%Document{}), do: :read_only

  @doc false
  def verify_transfer_binding(%Document{} = document, attrs),
    do: verify_binding(document, attrs)

  def verify_binding(%Document{} = document, attrs) do
    case ownership(document) do
      :native ->
        binding(document, attrs, "native", [])

      :requirement ->
        binding(document, attrs, "requirement", ["expected_requirement_id"])

      :dedicated ->
        {:error, {:not_found, %{}}}
    end
  end

  defp binding(document, attrs, scope, extra) do
    with :ok <- require_binding_keys(attrs, []),
         :ok <- compare_binding(document, attrs, scope),
         :ok <- require_binding_keys(attrs, extra) do
      if scope != "requirement" or attrs["expected_requirement_id"] == document.requirement_id,
        do: :ok,
        else: scope_conflict(document, scope)
    end
  end

  defp compare_binding(document, attrs, scope) do
    if attrs["scope_binding_id"] == document.scope_binding_id and attrs["scope"] == scope,
      do: :ok,
      else: scope_conflict(document, scope)
  end

  defp require_binding_keys(attrs, extra) do
    case Enum.reject(["scope", "scope_binding_id" | extra], &Map.has_key?(attrs, &1)) do
      [] -> :ok
      missing -> {:error, {:intent_required, %{missing: missing}}}
    end
  end

  defp scope_conflict(document, scope) do
    {:error,
     {:document_scope_conflict,
      %{
        scope: scope,
        scope_binding_id: document.scope_binding_id,
        requirement_id: document.requirement_id
      }}}
  end

  def parse(%{"sources" => _}),
    do: {:error, :bad_request, %{sources: ["requires the business search endpoint"]}}

  def parse(params) do
    with {:ok, kind} <- kind(params["kind"]),
         {:ok, requirement} <- requirement(params["requirement_id"]) do
      {:ok, %{} |> put_present(:kind, kind) |> put_present(:requirement_id, requirement)}
    end
  end

  def apply(query, filters) do
    filters = Map.new(filters)
    query = where(query, [document: d], d.is_native)

    query =
      case Map.get(filters, :requirement_id) do
        "all" -> query
        value when value in [nil, "none"] -> where(query, [document: d], is_nil(d.requirement_id))
        id -> where(query, [document: d], d.requirement_id == ^id)
      end

    case Map.get(filters, :kind) do
      nil -> query
      kind -> where(query, [document: d], d.kind == ^kind)
    end
  end

  defp kind(nil), do: {:ok, nil}

  defp kind(value) do
    case Enum.find(Document.kinds(), &(Atom.to_string(&1) == value)) do
      nil -> {:error, :bad_request, %{kind: ["is invalid"]}}
      kind -> {:ok, kind}
    end
  end

  defp requirement(value) when value in [nil, "none", "all"], do: {:ok, value}

  defp requirement(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{requirement_id: ["is invalid"]}}
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
