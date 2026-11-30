defmodule RintoPMO.Notify.DispatchWorker do
  @moduledoc false
  @max_attempts 5
  use Oban.Worker, queue: :notify, max_attempts: @max_attempts

  alias RintoPMO.Notify.Dispatch

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: Dispatch.run(job)

  @impl Oban.Worker
  def backoff(
        %Oban.Job{unsaved_error: %{reason: %Oban.PerformError{reason: {:error, {_, wait}}}}} = job
      )
      when is_integer(wait) and wait > 0 do
    # Feishu's Retry-After is a lower bound, not a second backoff policy.
    max(default_backoff(job), wait)
  end

  def backoff(job), do: default_backoff(job)

  defp default_backoff(job) do
    # Oban's Basic engine increments both counters on a snooze. Exclude contention
    # snoozes (and include attempts already used by a replaced job) in its backoff.
    attempt = @max_attempts - (job.max_attempts - job.attempt)
    Oban.Worker.backoff(%{job | attempt: attempt, max_attempts: @max_attempts})
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(40)
end
