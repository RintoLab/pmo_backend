defmodule RintoPMO.Repo.Migrations.CreateRequirementMulticaIssues do
  use Ecto.Migration

  def change do
    create table(:requirement_multica_issues, primary_key: false) do
      add :requirement_id, references(:requirements, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :issue_id, :uuid, primary_key: true
      add :workspace_slug, :text, null: false
    end
  end
end
