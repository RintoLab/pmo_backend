defmodule RintoPMO.Repo.Migrations.AddDocumentWorkingCopies do
  use Ecto.Migration

  def change do
    create table(:document_working_copies, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :document_id, references(:documents, type: :binary_id, on_delete: :delete_all),
        null: false

      add :base_revision_id,
          references(:document_revisions, type: :binary_id, on_delete: :delete_all), null: false

      add :actor_id, references(:actors, type: :binary_id), null: false
      add :version, :integer, null: false
      add :body, :map, null: false
      add :pending, {:array, :map}, null: false, default: []
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:document_working_copies, [:document_id, :base_revision_id, :actor_id])

    create table(:document_change_snapshots, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :document_id, references(:documents, type: :binary_id, on_delete: :delete_all),
        null: false

      add :base_revision_id,
          references(:document_revisions, type: :binary_id, on_delete: :delete_all), null: false

      add :actor_id, references(:actors, type: :binary_id), null: false
      add :change, :map, null: false
      add :computed_at, :utc_datetime_usec, null: false

      add :published_revision_id,
          references(:document_revisions, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:document_change_snapshots, [:document_id])
    create index(:document_change_snapshots, [:published_revision_id])

    alter table(:annotations) do
      add :revision_id, references(:document_revisions, type: :binary_id, on_delete: :nilify_all)

      add :change_snapshot_id,
          references(:document_change_snapshots, type: :binary_id, on_delete: :nilify_all)

      add :side, :text
      add :selection, :map
    end
  end
end
