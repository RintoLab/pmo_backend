defmodule RintoPMO.EventBus.ApprovalRevision do
  @moduledoc false

  import Ecto.Query
  alias RintoPMO.EventBus.{FactCardAction, KnowledgeCard}
  alias RintoPMO.Knowledge.{Fact, FactReads, FactRevision}
  alias RintoPMO.Repo

  def classify(%{source: "pmo", type: type, payload: %{"change" => change}}) do
    case {type, change} do
      {type, decision}
      when type in ["fact.updated", "habit.updated"] and decision in ["confirmed", "rejected"] ->
        :decision

      {"fact.created", "created"} ->
        {:candidate, :fact}

      {"fact.updated", "corrected"} ->
        {:candidate, :fact}

      {"habit.created", "created"} ->
        {:candidate, :habit}

      {"habit.updated", change} when change in ["edited", "corrected"] ->
        {:candidate, :habit}

      _ ->
        :ordinary
    end
  end

  def classify(_), do: :ordinary

  def candidate(event, type) do
    payload = event.payload

    with {:ok, id} <- uuid(payload["resource_id"]),
         {:ok, revision_id} <- candidate_id(event, type, id),
         {:ok, revision} <- FactReads.approval(type, %{id: id, revision_id: revision_id}),
         true <- matches?(event, type, revision) do
      {:ok, id, revision}
    else
      _ -> {:error, "invalid_candidate"}
    end
  end

  def decision(%{type: event_type, payload: payload}) do
    type = if event_type == "fact.updated", do: :fact, else: :habit

    with {:ok, id} <- uuid(payload["resource_id"]),
         {:ok, rid} <- revision_id(type, id, payload["revision_id"], sequence(payload)),
         {:ok, revision} <- FactReads.approval(type, %{id: id, revision_id: rid}),
         true <- revision.status == payload["change"],
         true <- type == :fact or consistent_sequences?(payload, revision.content_seq) do
      {:ok, type, id, revision}
    else
      _ -> {:error, "invalid_decision_revision"}
    end
  end

  # Both the historic receipt and the pending renderer must describe the same
  # snapshot. Never infer the candidate from a resource's live pointers.
  def matches?(event, :fact, revision) do
    case FactCardAction.candidate(event) do
      {:ok, target} ->
        target["id"] == revision.fact_id and target["revision_id"] == revision.revision_id and
          target["expected_current_revision_id"] == revision.base_revision_id

      :none ->
        false
    end
  end

  def matches?(event, :habit, revision) do
    case KnowledgeCard.action(event) do
      {:ok, :habit_confirm, %{"id" => id, "expected_content_seq" => seq}} ->
        p = event.payload

        id == revision.habit_id and seq == revision.content_seq and
          consistent_sequences?(p, seq) and
          agrees_when_present?(p, "habit_id", id) and habit_snapshot_matches?(p, revision)

      _ ->
        false
    end
  end

  defp habit_snapshot_matches?(payload, revision) do
    confirmation = payload["confirmation"]

    if Map.has_key?(payload, "revision_id") or Map.has_key?(confirmation, "revision_id") do
      payload["revision_id"] == revision.revision_id and
        payload["pending_revision_id"] == revision.revision_id and
        Map.fetch(payload, "current_revision_id") == {:ok, revision.base_revision_id} and
        agrees_when_present?(payload, "base_revision_id", revision.base_revision_id) and
        confirmation["revision_id"] == revision.revision_id and
        Map.fetch(confirmation, "expected_current_revision_id") ==
          {:ok, revision.base_revision_id}
    else
      true
    end
  end

  def kind(:fact), do: "fact_review"
  def kind(:habit), do: "habit_review"

  def legacy_kind(:fact), do: kind(:fact)
  def legacy_kind(:habit), do: "habit_confirm"

  defp agrees_when_present?(map, key, value),
    do: not Map.has_key?(map, key) or map[key] == value

  def reviewable?(revision),
    do: revision.reviewable and revision.base_revision_id == revision.current_revision_id

  defp candidate_id(event, :fact, _id) do
    case FactCardAction.candidate(event) do
      {:ok, target} -> uuid(target["revision_id"])
      :none -> :error
    end
  end

  defp candidate_id(event, :habit, id) do
    case KnowledgeCard.action(event) do
      {:ok, :habit_confirm, params} ->
        revision_id(:habit, id, event.payload["revision_id"], params["expected_content_seq"])

      _ ->
        :error
    end
  end

  defp revision_id(:habit, id, nil, seq) when is_integer(seq) and seq > 0 do
    query =
      from f in Fact.of_type(:habit),
        join: r in FactRevision,
        on: r.fact_id == f.id,
        where: f.id == ^id and r.habit_content_seq == ^seq,
        select: r.id,
        limit: 2

    case Repo.all(query) do
      [rid] -> {:ok, rid}
      _ -> :error
    end
  end

  defp revision_id(_type, _id, rid, _seq), do: uuid(rid)

  defp sequence(payload), do: payload["content_seq"] || payload["expected_content_seq"]

  defp consistent_sequences?(payload, seq) do
    Enum.all?(["content_seq", "expected_content_seq"], fn key ->
      not Map.has_key?(payload, key) or payload[key] == seq
    end)
  end

  defp uuid(id) when is_binary(id) and byte_size(id) == 36, do: Ecto.UUID.cast(id)
  defp uuid(_), do: :error
end
