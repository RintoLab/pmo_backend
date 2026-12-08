defmodule RintoPMO.Repo.Migrations.RemoveProjects do
  use Ecto.Migration

  def up do
    drop constraint(:documents, :documents_requirement_project_check)
    drop constraint(:publish_webhook_rules, :publish_webhook_scope)

    for source <- [:documents, :tasks, :requirements, :publish_webhook_rules] do
      alter table(source) do
        remove :project_id
      end
    end

    alter table(:publish_webhook_rules) do
      remove :scope
    end

    alter table(:links) do
      remove :target_slug
    end

    # PostgreSQL removes the FKs and indexes that use the dropped columns.
    # Keep the remaining hierarchy and planning access paths.
    create index(:requirements, [:parent_id], where: "archived_at IS NULL")
    create index(:requirements, [:planned_start_on], where: "planned_start_on IS NOT NULL")
    create index(:tasks, [:status])

    # Reviews are already independent. The historical project_facts table is
    # now facts; project_repos and repo_credentials were already retired.
    drop table(:projects)
  end

  def down do
    raise "Project ownership cannot be reconstructed; restore a pre-migration backup."
  end
end
