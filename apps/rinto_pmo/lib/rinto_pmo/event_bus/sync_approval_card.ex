defmodule RintoPMO.EventBus.SyncApprovalCard do
  @moduledoc "Updates a proven original message without touching the send receipt."
  import Ecto.Query
  require Logger

  alias RintoPMO.EventBus.{ApprovalCard, ApprovalDecision, BotChannel, KnowledgeCard}
  alias RintoPMO.Knowledge.FactReads
  alias RintoPMO.Repo

  @budget 5
  # One final execution to record uncertainty if the last PATCH lost its worker.
  use Oban.Worker, queue: :default, max_attempts: @budget + 1

  @impl true
  def perform(%Oban.Job{args: %{"card_id" => id}} = job) do
    case Repo.transact(fn -> claim(id, job) end) do
      {:ok, :skip} -> :ok
      {:ok, {:patch, card}} -> finish(card, patch(card))
      {:error, reason} -> {:error, reason}
    end
  end

  defp claim(id, job) do
    card = locked(id)

    cond do
      card.job_id != job.id or card.job_attempt >= job.attempt ->
        {:ok, :skip}

      card.state not in ["pending", "retry", "patching"] ->
        {:ok, :skip}

      card.attempts >= @budget ->
        save(card, state: "unconfirmed", reason: "patch_result_unknown", uncertain: true)
        {:ok, :skip}

      true ->
        previous_unknown = card.uncertain or card.state == "patching"

        card =
          save(card,
            state: "patching",
            job_attempt: job.attempt,
            attempts: card.attempts + 1,
            uncertain: previous_unknown,
            reason: "patch_result_unknown"
          )

        {:ok, {:patch, card}}
    end
  end

  defp patch(card) do
    decision = Repo.get!(ApprovalDecision, card.decision_revision_id).decision
    type = if card.resource_type == "fact", do: :fact, else: :habit

    case FactReads.approval(type, %{id: card.resource_id, revision_id: card.revision_id}) do
      {:ok, %{status: ^decision} = revision} ->
        rendered = KnowledgeCard.render_approval(type, revision, {:terminal, decision, card.kind})
        BotChannel.patch_approval(card, rendered)

      _ ->
        {:rejected, "invalid_decision_revision"}
    end
  end

  defp finish(card, result) do
    {attrs, reply} = outcome(card, result)

    Repo.transact(fn ->
      current = locked(card.id)

      if current.job_id == card.job_id and current.job_attempt == card.job_attempt and
           current.state == "patching" do
        save(current, attrs)

        log_result(card, attrs)
      end

      {:ok, reply}
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp log_result(card, attrs) do
    Logger.info(fn ->
      "Feishu approval sync revision_id=#{card.revision_id} target_id=#{card.target_id} " <>
        "delivery_id=#{card.delivery_id} message_id=#{card.message_id} " <>
        "attempt=#{card.attempts} state=#{attrs[:state]} reason=#{attrs[:reason]}"
    end)
  end

  defp outcome(_card, :ok), do: {[state: "succeeded", reason: nil, uncertain: false], :ok}

  defp outcome(card, {:retry, reason, wait, unknown?}) do
    uncertain = unknown? or card.uncertain

    if card.attempts < @budget do
      {[state: "retry", reason: reason, uncertain: uncertain],
       {:error, {:approval_patch_retry, wait, card.attempts}}}
    else
      {[state: terminal(uncertain), reason: "retry_exhausted:" <> reason, uncertain: uncertain],
       :ok}
    end
  end

  defp outcome(card, {:rejected, reason}),
    do: {[state: terminal(card.uncertain), reason: reason], :ok}

  @impl true
  def backoff(
        %Oban.Job{
          unsaved_error: %{
            reason: %Oban.PerformError{reason: {:error, {:approval_patch_retry, wait, attempt}}}
          }
        } = job
      ),
      do: max(wait, super(%{job | attempt: attempt, max_attempts: @budget}))

  def backoff(job), do: super(job)

  defp terminal(true), do: "unconfirmed"
  defp terminal(false), do: "failed"

  defp locked(id), do: Repo.one!(from c in ApprovalCard, where: c.id == ^id, lock: "FOR UPDATE")
  defp save(row, attrs), do: Repo.update!(Ecto.Changeset.change(row, attrs))
end
