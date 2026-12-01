defmodule RintoPMO.Repo.Migrations.RetireAutomaticAiJobs do
  use Ecto.Migration

  def up do
    # During the first cutover stop old workers before running this migration.
    # Cancel only unfinished jobs of the retired workers; do not touch business
    # values, topic records, settings rows, or the shared queue's other jobs.
    execute("""
    UPDATE oban_jobs
    SET state = 'cancelled', cancelled_at = CURRENT_TIMESTAMP
    WHERE state IN ('available', 'scheduled', 'executing', 'retryable')
      AND worker IN (
        'RintoPMO.Tasks.EstimationWorker',
        'RintoPMO.Requirements.EstimationWorker',
        'RintoPMO.Requirements.PrioritizationWorker',
        'RintoPMO.Conversations.TitleWorker'
      )
    """)
  end

  # Rolling the schema back must not make cancelled work runnable again.
  def down, do: :ok
end
