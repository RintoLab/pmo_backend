defmodule RintoPMO.Repo.Migrations.CreateMcpCredentials do
  use Ecto.Migration

  def change do
    create table(:mcp_credentials, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :actor_id, references(:actors, type: :binary_id), null: false
      add :issued_by_id, references(:actors, type: :binary_id), null: false
      add :revoked_by_id, references(:actors, type: :binary_id)
      add :digest, :binary
      add :capability_keys, {:array, :text}, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :revoked_at, :utc_datetime_usec
    end

    create unique_index(:mcp_credentials, [:digest], where: "digest IS NOT NULL")

    create constraint(:mcp_credentials, :mcp_credentials_lifecycle,
             check: """
             (digest IS NOT NULL AND octet_length(digest) = 32 AND revoked_at IS NULL AND revoked_by_id IS NULL)
             OR (digest IS NULL AND revoked_at IS NOT NULL AND revoked_by_id IS NOT NULL)
             """
           )
  end
end
