defmodule RintoPMO.Repo.Migrations.AddMcpGrantRevisionsAndAudit do
  use Ecto.Migration

  def change do
    execute "SET LOCAL lock_timeout = '5s'", "SET LOCAL lock_timeout = '5s'"

    alter table(:mcp_credentials) do
      add :grant_revision, :bigint, null: false, default: 1
    end

    create constraint(:mcp_credentials, :positive_grant_revision, check: "grant_revision > 0")

    create table(:mcp_grant_changes, primary_key: false) do
      add :credential_id, references(:mcp_credentials, type: :binary_id), primary_key: true
      add :grant_revision, :bigint, primary_key: true
      add :actor_id, references(:actors, type: :binary_id), null: false
      add :manager_id, references(:actors, type: :binary_id), null: false
      add :intent, :text, null: false
      add :previous_keys, {:array, :text}, null: false
      add :capability_keys, {:array, :text}, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end
  end
end
