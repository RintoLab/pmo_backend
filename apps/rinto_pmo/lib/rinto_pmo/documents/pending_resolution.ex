defmodule RintoPMO.Documents.PendingResolution do
  @moduledoc false
  use RintoPMO, :schema
  import Ecto.Query

  alias RintoPMO.Documents.{DocumentBlock, DocumentRevision}

  @primary_key false
  schema "document_pending_resolutions" do
    field :document_id, UUIDv7, primary_key: true
    field :pending_id, UUIDv7, primary_key: true
    field :source_actor_id, UUIDv7
    field :source_base_revision_id, UUIDv7
    field :source_copy_id, UUIDv7
    field :source_copy_version, :integer
    field :source_change, :map
    field :scope_binding_id, UUIDv7
    field :before_revision_id, UUIDv7
    field :after_revision_id, UUIDv7
    field :carrier_actor_id, UUIDv7
    field :carrier_copy_id, UUIDv7
    field :carrier_copy_version, :integer
    field :resolved_by_actor_id, UUIDv7
    field :outcome, Ecto.Enum, values: [:merged_published, :discarded, :saved_by_author]
    field :result_copy_id, UUIDv7
    field :result_copy_version, :integer
    field :result_details, :map
    field :proposal_count, :integer
    field :pending_count, :integer
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @identity ~w(actor_id base_revision_id source_copy_id source_copy_version)
  @effect ~w(operation block_id before after before_after_block_id after_block_id anchors gap_ordinal reason)

  def validate_source(repo, document, copy, item) do
    with %{
           "id" => id,
           "actor_id" => actor,
           "base_revision_id" => base,
           "source_copy_id" => source,
           "source_copy_version" => version,
           "operation" => operation,
           "block_id" => block,
           "reason" => reason,
           "before" => before,
           "after" => after_text
         } <- item,
         true <-
           actor == copy.actor_id and is_integer(version) and version > 0 and
             valid_id?(id) and valid_id?(source) and valid_id?(base) and is_binary(reason),
         true <- valid_effect?(operation, block, before, after_text, item),
         true <-
           repo.exists?(
             from r in DocumentRevision, where: r.id == ^base and r.document_id == ^document.id
           ),
         true <- source_block?(repo, operation, base, block, before),
         false <-
           repo.exists?(
             from r in __MODULE__, where: r.document_id == ^document.id and r.pending_id == ^id
           ) do
      :ok
    else
      _ ->
        {:error,
         {:working_copy_conflict, %{working_copy_id: copy.id, working_copy_version: copy.version}}}
    end
  end

  defp source_block?(repo, "insert", _base, block, _before),
    do: not repo.exists?(from b in DocumentBlock, where: b.block_id == ^block)

  defp source_block?(repo, "title", base, nil, before),
    do:
      repo.exists?(
        from b in DocumentBlock,
          where: b.revision_id == ^base and b.role == :title and b.content == ^before
      )

  defp source_block?(repo, _operation, base, block, before),
    do:
      repo.exists?(
        from b in DocumentBlock,
          where:
            b.revision_id == ^base and b.role == :body and b.block_id == ^block and
              b.content == ^before
      )

  defp valid_effect?("title", nil, before, after_text, _item),
    do: is_binary(before) and is_binary(after_text)

  defp valid_effect?("delete", block, before, nil, _item),
    do: valid_id?(block) and is_binary(before)

  defp valid_effect?(op, block, before, after_text, item) when op in ~w(update move insert) do
    valid_id?(block) and is_binary(after_text) and
      if(op == "insert", do: is_nil(before), else: is_binary(before)) and
      (op == "update" or valid_predecessors?(item))
  end

  defp valid_effect?(_, _, _, _, _), do: false

  defp valid_predecessors?(item) do
    Enum.all?(~w(before_after_block_id after_block_id), fn key ->
      Map.has_key?(item, key) and (is_nil(item[key]) or valid_id?(item[key]))
    end)
  end

  defp valid_id?(id) when is_binary(id), do: match?({:ok, ^id}, UUIDv7.cast(id))
  defp valid_id?(_), do: false

  def source(item), do: Map.take(item, @identity ++ @effect)

  def carrier(copy) do
    %{actor_id: copy.actor_id, working_copy_id: copy.id, working_copy_version: copy.version}
  end

  def record(
        repo,
        %{document: document, head: head, copy: copy, actor: actor, item: item},
        result
      ) do
    %__MODULE__{
      document_id: document.id,
      pending_id: item["id"],
      source_actor_id: item["actor_id"],
      source_base_revision_id: item["base_revision_id"],
      source_copy_id: item["source_copy_id"],
      source_copy_version: item["source_copy_version"],
      source_change: Map.take(item, @effect),
      scope_binding_id: document.scope_binding_id,
      before_revision_id: head.id,
      after_revision_id: result.head.id,
      carrier_actor_id: copy.actor_id,
      carrier_copy_id: copy.id,
      carrier_copy_version: copy.version,
      resolved_by_actor_id: actor.id,
      outcome: result.outcome,
      result_copy_id: result.copy && result.copy.id,
      result_copy_version: result.copy && result.copy.version,
      result_details: result.details,
      proposal_count: result.remaining.proposal_count,
      pending_count: result.remaining.pending_count
    }
    |> repo.insert()
  end

  def view(r, full? \\ false) do
    source = %{
      "actor_id" => r.source_actor_id,
      "base_revision_id" => r.source_base_revision_id,
      "source_copy_id" => r.source_copy_id,
      "source_copy_version" => r.source_copy_version
    }

    %{
      document_id: r.document_id,
      pending_id: r.pending_id,
      outcome: r.outcome,
      scope_binding_id: r.scope_binding_id,
      source: if(full?, do: Map.merge(source, r.source_change), else: source),
      carrier: %{
        actor_id: r.carrier_actor_id,
        working_copy_id: r.carrier_copy_id,
        working_copy_version: r.carrier_copy_version
      },
      resolved_by_actor_id: r.resolved_by_actor_id,
      before_revision_id: r.before_revision_id,
      after_revision_id: r.after_revision_id,
      result_working_copy:
        if(r.result_copy_id, do: %{id: r.result_copy_id, version: r.result_copy_version}),
      remaining_at_resolution: %{proposal_count: r.proposal_count, pending_count: r.pending_count},
      resolved_at: r.inserted_at,
      result:
        if(full?, do: r.result_details, else: Map.drop(r.result_details, ["title", "content"]))
    }
  end
end
