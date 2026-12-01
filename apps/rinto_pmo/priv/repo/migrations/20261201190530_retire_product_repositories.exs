defmodule RintoPMO.Repo.Migrations.RetireProductRepositories do
  use Ecto.Migration

  def up do
    execute """
    UPDATE oban_jobs SET state = 'cancelled', cancelled_at = now()
    WHERE worker = 'RintoPMO.Workspace.SyncWorker'
      AND state NOT IN ('completed', 'discarded', 'cancelled')
    """

    execute "UPDATE task_document_entries SET baseline = baseline - 'repo_id' WHERE baseline ? 'repo_id'"

    alter table(:tasks) do
      remove :repo_id
    end

    drop table(:project_repos)
    drop table(:repo_credentials)
  end

  def down do
    raise "Repository credentials and task mappings cannot be reconstructed; restore a pre-migration backup."
  end
end
