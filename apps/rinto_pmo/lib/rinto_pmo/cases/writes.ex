defmodule RintoPMO.Cases.Writes do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Actors.Actor

  alias RintoPMO.Cases.{
    Case,
    CaseEdit,
    CaseKnowledgeLink,
    CaseLabel,
    CaseRelation,
    Input,
    Projection
  }

  alias RintoPMO.Knowledge.{Fact, Request}

  @max_delete_relock_attempts 3

  @type audit :: %{actor_id: String.t(), channel: String.t()}

  @spec register(map(), audit()) ::
          {:ok, %{id: String.t(), seq: pos_integer()}}
          | {:error, atom()}
          | {:error, atom(), map()}
  def register(attrs, %{actor_id: actor_id, channel: channel})
      when is_binary(actor_id) and channel in ["web", "mcp"] do
    with {:ok, %{editable: editable, request_id: request_id}} <- Input.parse_register(attrs),
         {:ok, receipt} <-
           Request.run("case_register", actor_id, request_id, editable, fn ->
             insert_registered_case(editable, actor_id, channel)
           end) do
      {:ok, %{id: receipt["id"], seq: receipt["seq"]}}
    end
  end

  defp insert_registered_case(editable, actor_id, channel) do
    with :ok <- validate_decided_by_actors(editable["decided_by"]) do
      row =
        Repo.insert!(%Case{
          id: UUIDv7.generate(),
          title: editable["title"],
          conditions: editable["conditions"],
          options: editable["options"],
          decision: editable["decision"],
          rationale: editable["rationale"],
          decided_by: editable["decided_by"],
          sources: editable["sources"],
          seq: 1,
          created_at: DateTime.utc_now(),
          created_by: actor_id,
          channel: channel
        })

      {:ok, %{"id" => row.id, "seq" => 1}}
    end
  end

  @spec update(String.t(), map(), audit()) ::
          {:ok, %{id: String.t(), seq: pos_integer(), changed: boolean()}}
          | {:error, atom()}
          | {:error, atom(), map()}
  def update(id, attrs, %{actor_id: actor_id, channel: channel})
      when is_binary(actor_id) and channel in ["web", "mcp"] do
    with {:ok, id} <- Input.parse_uuid(id, "id"),
         {:ok, %{expected_seq: expected_seq, patch: patch, correction_note: note}} <-
           Input.parse_update(attrs) do
      Repo.transact(fn -> do_update(id, expected_seq, patch, note, actor_id, channel) end)
    end
  end

  defp do_update(id, expected_seq, patch, note, actor_id, channel) do
    with {:ok, row} <- lock_case(id),
         :ok <- check_seq(row, expected_seq),
         current_editable = Input.editable_from_case(row),
         {:ok, merged} <- Input.validate_merged_editable(current_editable, patch),
         :ok <- validate_decided_by_actors(merged["decided_by"]) do
      apply_update_if_changed(id, row, current_editable, merged, note, actor_id, channel)
    end
  end

  defp apply_update_if_changed(id, row, current_editable, merged, note, actor_id, channel) do
    case Projection.changed_fields(current_editable, merged) do
      [] ->
        {:ok, %{id: id, seq: row.seq, changed: false}}

      changed ->
        new_seq = row.seq + 1
        now = DateTime.utc_now()

        {1, _} =
          Repo.update_all(
            from(c in Case, where: c.id == ^id),
            set: [
              title: merged["title"],
              conditions: merged["conditions"],
              options: merged["options"],
              decision: merged["decision"],
              rationale: merged["rationale"],
              decided_by: merged["decided_by"],
              sources: merged["sources"],
              seq: new_seq
            ]
          )

        Repo.insert!(%CaseEdit{
          id: UUIDv7.generate(),
          case_id: id,
          seq: new_seq,
          actor_id: actor_id,
          channel: channel,
          at: now,
          changed_fields: changed,
          note: note
        })

        {:ok, %{id: id, seq: new_seq, changed: true}}
    end
  end

  @spec void(String.t(), audit()) ::
          {:ok, %{id: String.t(), changed: boolean()}}
          | {:error, :not_found}
          | {:error, :validation_error, map()}
  def void(id, %{actor_id: actor_id, channel: channel})
      when is_binary(actor_id) and channel in ["web", "mcp"] do
    with {:ok, id} <- Input.parse_uuid(id, "id") do
      Repo.transact(fn -> do_void(id, actor_id, channel) end)
    end
  end

  defp do_void(id, actor_id, channel) do
    with {:ok, row} <- lock_case(id) do
      apply_void(id, row, actor_id, channel)
    end
  end

  defp apply_void(id, %Case{pending_delete_at: nil}, actor_id, channel) do
    {1, _} =
      Repo.update_all(
        from(c in Case, where: c.id == ^id),
        set: [
          pending_delete_actor_id: actor_id,
          pending_delete_channel: channel,
          pending_delete_at: DateTime.utc_now()
        ],
        inc: [seq: 1]
      )

    {:ok, %{id: id, changed: true}}
  end

  defp apply_void(id, %Case{}, _actor_id, _channel), do: {:ok, %{id: id, changed: false}}

  @spec unvoid(String.t(), term(), audit()) ::
          {:ok, %{id: String.t(), changed: boolean()}}
          | {:error, :not_found | :case_seq_conflict}
          | {:error, :validation_error, map()}
  def unvoid(id, expected_seq, %{actor_id: actor_id, channel: channel})
      when is_binary(actor_id) and channel in ["web", "mcp"] do
    with {:ok, id} <- Input.parse_uuid(id, "id"),
         {:ok, expected_seq} <- Input.parse_expected_seq(expected_seq) do
      Repo.transact(fn -> do_unvoid(id, expected_seq) end)
    end
  end

  defp do_unvoid(id, expected_seq) do
    with {:ok, row} <- lock_case(id) do
      apply_unvoid(id, row, expected_seq)
    end
  end

  defp apply_unvoid(id, %Case{pending_delete_at: nil}, _expected_seq),
    do: {:ok, %{id: id, changed: false}}

  defp apply_unvoid(id, %Case{seq: expected_seq}, expected_seq) do
    {1, _} =
      Repo.update_all(
        from(c in Case, where: c.id == ^id),
        set: [
          pending_delete_actor_id: nil,
          pending_delete_channel: nil,
          pending_delete_at: nil
        ],
        inc: [seq: 1]
      )

    {:ok, %{id: id, changed: true}}
  end

  defp apply_unvoid(_id, %Case{}, _expected_seq), do: {:error, :case_seq_conflict}

  @spec link_knowledge(String.t(), :fact | :habit, String.t(), audit()) ::
          {:ok, %{id: String.t(), changed: boolean()}}
          | {:error, :not_found | :knowledge_archived_read_only}
          | {:error, :validation_error, map()}
  def link_knowledge(case_id, type, target_id, %{actor_id: actor_id, channel: channel})
      when type in [:fact, :habit] and is_binary(actor_id) and channel in ["web", "mcp"] do
    with {:ok, case_id} <- Input.parse_uuid(case_id, "id"),
         {:ok, target_id} <- Input.parse_uuid(target_id, "target_id") do
      Repo.transact(fn -> do_link_knowledge(case_id, type, target_id, actor_id, channel) end)
    end
  end

  defp do_link_knowledge(case_id, type, target_id, actor_id, channel) do
    with {:ok, _case_row} <- lock_case(case_id),
         {:ok, fact} <- lock_knowledge_share(type, target_id),
         :ok <- ensure_unarchived_knowledge(fact) do
      upsert_knowledge_link(case_id, target_id, actor_id, channel)
    end
  end

  defp upsert_knowledge_link(case_id, target_id, actor_id, channel) do
    case Repo.one(
           from l in CaseKnowledgeLink,
             where: l.case_id == ^case_id and l.knowledge_id == ^target_id,
             select: l.id
         ) do
      existing_id when is_binary(existing_id) ->
        {:ok, %{id: existing_id, changed: false}}

      nil ->
        edge =
          Repo.insert!(%CaseKnowledgeLink{
            id: UUIDv7.generate(),
            case_id: case_id,
            knowledge_id: target_id,
            created_at: DateTime.utc_now(),
            actor_id: actor_id,
            channel: channel
          })

        {1, _} = Repo.update_all(from(c in Case, where: c.id == ^case_id), inc: [seq: 1])
        {:ok, %{id: edge.id, changed: true}}
    end
  end

  @spec unlink_knowledge(String.t(), :fact | :habit, String.t(), audit()) ::
          {:ok, %{changed: boolean()}}
          | {:error, :not_found}
          | {:error, :validation_error, map()}
  def unlink_knowledge(case_id, type, target_id, %{actor_id: actor_id, channel: channel})
      when type in [:fact, :habit] and is_binary(actor_id) and channel in ["web", "mcp"] do
    with {:ok, case_id} <- Input.parse_uuid(case_id, "id"),
         {:ok, target_id} <- Input.parse_uuid(target_id, "target_id") do
      Repo.transact(fn -> do_unlink_knowledge(case_id, type, target_id) end)
    end
  end

  defp do_unlink_knowledge(case_id, type, target_id) do
    with {:ok, _case_row} <- lock_case(case_id),
         {:ok, _fact} <- lock_knowledge_share(type, target_id) do
      delete_knowledge_link(case_id, target_id)
    end
  end

  defp delete_knowledge_link(case_id, target_id) do
    case Repo.delete_all(
           from l in CaseKnowledgeLink,
             where: l.case_id == ^case_id and l.knowledge_id == ^target_id
         ) do
      {0, _} ->
        {:ok, %{changed: false}}

      {1, _} ->
        {1, _} = Repo.update_all(from(c in Case, where: c.id == ^case_id), inc: [seq: 1])
        {:ok, %{changed: true}}
    end
  end

  @spec link_case(String.t(), String.t(), String.t(), audit()) ::
          {:ok, %{id: String.t(), changed: boolean()}}
          | {:error, :not_found | :case_self_link | :case_link_conflict}
          | {:error, :validation_error, map()}
  def link_case(from_id, to_id, kind, %{actor_id: actor_id, channel: channel})
      when is_binary(actor_id) and channel in ["web", "mcp"] do
    with {:ok, from_id} <- Input.parse_uuid(from_id, "id"),
         {:ok, to_id} <- Input.parse_uuid(to_id, "target_id"),
         {:ok, kind} <- Input.parse_relation_kind(kind),
         :ok <- reject_self_link(from_id, to_id) do
      Repo.transact(fn -> do_link_case(from_id, to_id, kind, actor_id, channel) end)
    end
  end

  defp do_link_case(from_id, to_id, kind, actor_id, channel) do
    with :ok <- lock_case_pair(from_id, to_id) do
      upsert_case_relation(from_id, to_id, kind, actor_id, channel)
    end
  end

  defp upsert_case_relation(from_id, to_id, kind, actor_id, channel) do
    case existing_case_relation(from_id, to_id) do
      %CaseRelation{id: edge_id, from_case_id: ^from_id, to_case_id: ^to_id, kind: ^kind} ->
        {:ok, %{id: edge_id, changed: false}}

      %CaseRelation{} ->
        {:error, :case_link_conflict}

      nil ->
        edge =
          Repo.insert!(%CaseRelation{
            id: UUIDv7.generate(),
            from_case_id: from_id,
            to_case_id: to_id,
            kind: kind,
            created_at: DateTime.utc_now(),
            actor_id: actor_id,
            channel: channel
          })

        {2, _} =
          Repo.update_all(from(c in Case, where: c.id in ^[from_id, to_id]), inc: [seq: 1])

        {:ok, %{id: edge.id, changed: true}}
    end
  end

  @spec unlink_case(String.t(), String.t(), String.t(), audit()) ::
          {:ok, %{changed: boolean()}}
          | {:error, :not_found | :case_self_link | :case_link_conflict}
          | {:error, :validation_error, map()}
  def unlink_case(from_id, to_id, kind, %{actor_id: actor_id, channel: channel})
      when is_binary(actor_id) and channel in ["web", "mcp"] do
    with {:ok, from_id} <- Input.parse_uuid(from_id, "id"),
         {:ok, to_id} <- Input.parse_uuid(to_id, "target_id"),
         {:ok, kind} <- Input.parse_relation_kind(kind),
         :ok <- reject_self_link(from_id, to_id) do
      Repo.transact(fn -> do_unlink_case(from_id, to_id, kind) end)
    end
  end

  defp do_unlink_case(from_id, to_id, kind) do
    with :ok <- lock_case_pair(from_id, to_id) do
      delete_case_relation(from_id, to_id, kind)
    end
  end

  defp delete_case_relation(from_id, to_id, kind) do
    case existing_case_relation(from_id, to_id) do
      %CaseRelation{id: edge_id, from_case_id: ^from_id, to_case_id: ^to_id, kind: ^kind} ->
        {1, _} = Repo.delete_all(from r in CaseRelation, where: r.id == ^edge_id)

        {2, _} =
          Repo.update_all(from(c in Case, where: c.id in ^[from_id, to_id]), inc: [seq: 1])

        {:ok, %{changed: true}}

      %CaseRelation{} ->
        {:error, :case_link_conflict}

      nil ->
        {:ok, %{changed: false}}
    end
  end

  @spec delete_permanently(String.t(), term(), audit(), keyword()) ::
          :ok
          | {:error, :forbidden | :not_found | :case_seq_conflict | :case_delete_contended}
          | {:error, :validation_error, map()}
  def delete_permanently(id, expected_seq, audit, opts \\ [])

  def delete_permanently(id, expected_seq, %{actor_id: actor_id, channel: "web"}, opts)
      when is_binary(actor_id) do
    with :ok <- ensure_human_actor(actor_id),
         {:ok, id} <- Input.parse_uuid(id, "id"),
         {:ok, expected_seq} <- Input.parse_expected_seq(expected_seq) do
      do_delete_permanently(id, expected_seq, opts, 1)
    end
  end

  def delete_permanently(_id, _expected_seq, _audit, _opts), do: {:error, :forbidden}

  defp do_delete_permanently(_id, _expected_seq, _opts, attempt)
       when attempt > @max_delete_relock_attempts do
    {:error, :case_delete_contended}
  end

  defp do_delete_permanently(id, expected_seq, opts, attempt) do
    result = Repo.transact(fn -> attempt_delete_permanently(id, expected_seq, opts, attempt) end)

    case result do
      {:ok, :deleted} -> :ok
      {:error, :relock_required} -> do_delete_permanently(id, expected_seq, opts, attempt + 1)
      {:error, reason} -> {:error, reason}
    end
  end

  defp attempt_delete_permanently(id, expected_seq, opts, attempt) do
    candidate_neighbors = neighbor_case_ids(id)

    if hook = Keyword.get(opts, :on_before_lock) do
      hook.(attempt)
    end

    lock_ids = [id | candidate_neighbors] |> Enum.uniq() |> Enum.sort()

    locked_map =
      Repo.all(
        from c in Case,
          where: c.id in ^lock_ids,
          order_by: [asc: c.id],
          lock: "FOR UPDATE",
          select: {c.id, c.seq}
      )
      |> Map.new()

    verify_and_delete(id, expected_seq, locked_map, opts)
  end

  defp verify_and_delete(id, expected_seq, locked_map, opts) do
    case Map.fetch(locked_map, id) do
      :error ->
        {:error, :not_found}

      {:ok, seq} when seq != expected_seq ->
        {:error, :case_seq_conflict}

      {:ok, ^expected_seq} ->
        actual_neighbors = neighbor_case_ids(id)
        locked_set = MapSet.new(Map.keys(locked_map))

        if MapSet.subset?(MapSet.new(actual_neighbors), locked_set) do
          execute_atomic_delete(id, actual_neighbors, opts)
        else
          {:error, :relock_required}
        end
    end
  end

  defp execute_atomic_delete(id, actual_neighbors, opts) do
    Repo.delete_all(from l in CaseKnowledgeLink, where: l.case_id == ^id)
    Repo.delete_all(from r in CaseRelation, where: r.from_case_id == ^id or r.to_case_id == ^id)
    Repo.delete_all(from cl in CaseLabel, where: cl.case_id == ^id)
    Repo.delete_all(from e in CaseEdit, where: e.case_id == ^id)

    if hook = Keyword.get(opts, :on_before_final_delete) do
      hook.()
    end

    if actual_neighbors != [] do
      expected_count = length(actual_neighbors)

      {^expected_count, _} =
        Repo.update_all(from(c in Case, where: c.id in ^actual_neighbors), inc: [seq: 1])
    end

    {1, _} = Repo.delete_all(from(c in Case, where: c.id == ^id))
    {:ok, :deleted}
  end

  # -- Helpers --

  defp neighbor_case_ids(id) do
    from(r in CaseRelation,
      where: r.from_case_id == ^id or r.to_case_id == ^id,
      select: {r.from_case_id, r.to_case_id}
    )
    |> Repo.all()
    |> Enum.map(fn
      {^id, other} -> other
      {other, ^id} -> other
    end)
    |> Enum.uniq()
  end

  defp lock_case(id) do
    case Repo.one(from c in Case, where: c.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      %Case{} = row -> {:ok, row}
    end
  end

  defp lock_case_pair(a, b) do
    ids = Enum.sort([a, b])

    locked =
      Repo.all(
        from c in Case,
          where: c.id in ^ids,
          order_by: [asc: c.id],
          lock: "FOR UPDATE",
          select: c.id
      )

    if length(locked) == 2, do: :ok, else: {:error, :not_found}
  end

  defp lock_knowledge_share(type, id) do
    case Repo.one(from f in Fact.of_type(type), where: f.id == ^id, lock: "FOR SHARE") do
      nil -> {:error, :not_found}
      %Fact{} = fact -> {:ok, fact}
    end
  end

  defp ensure_unarchived_knowledge(%Fact{archived_at: nil}), do: :ok
  defp ensure_unarchived_knowledge(%Fact{}), do: {:error, :knowledge_archived_read_only}

  defp existing_case_relation(from_id, to_id) do
    Repo.one(
      from r in CaseRelation,
        where:
          (r.from_case_id == ^from_id and r.to_case_id == ^to_id) or
            (r.from_case_id == ^to_id and r.to_case_id == ^from_id)
    )
  end

  defp check_seq(%Case{seq: seq}, seq), do: :ok
  defp check_seq(%Case{}, _expected), do: {:error, :case_seq_conflict}

  defp reject_self_link(id, id), do: {:error, :case_self_link}
  defp reject_self_link(_from_id, _to_id), do: :ok

  defp ensure_human_actor(actor_id) do
    case Repo.one(from a in Actor, where: a.id == ^actor_id, select: a.source) do
      :human -> :ok
      _ -> {:error, :forbidden}
    end
  end

  defp validate_decided_by_actors(%{"people" => people}) do
    indexed_ids =
      people
      |> Enum.with_index()
      |> Enum.filter(fn {p, _idx} -> is_binary(p["actor_id"]) end)

    if indexed_ids == [] do
      :ok
    else
      ids = indexed_ids |> Enum.map(fn {p, _} -> p["actor_id"] end) |> Enum.uniq()

      actors_by_id =
        from(a in Actor, where: a.id in ^ids, select: {a.id, a.kind})
        |> Repo.all()
        |> Map.new()

      errors =
        Enum.reduce(indexed_ids, %{}, fn {person, idx}, acc ->
          check_actor_match(actors_by_id, person, idx, acc)
        end)

      if map_size(errors) == 0, do: :ok, else: {:error, :validation_error, errors}
    end
  end

  defp check_actor_match(actors_by_id, person, idx, acc) do
    key = "decided_by.people.#{idx}.actor_id"

    case Map.fetch(actors_by_id, person["actor_id"]) do
      :error ->
        Map.put(acc, key, ["does not reference a known actor"])

      {:ok, actor_kind} ->
        if Atom.to_string(actor_kind) == person["kind"] do
          acc
        else
          Map.put(acc, key, ["actor kind does not match person kind"])
        end
    end
  end
end
