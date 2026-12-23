defmodule RintoPMO.Repo.Migrations.CreateDocumentBackedCases do
  use Ecto.Migration

  def change do
    create table(:cases, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :document_id, references(:documents, type: :binary_id, on_delete: :restrict),
        null: false

      add :pending_delete, :boolean, null: false, default: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:cases, [:document_id])
    create index(:cases, [:inserted_at, :id])

    create table(:case_facts, primary_key: false) do
      add :case_id, references(:cases, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :fact_id, references(:facts, type: :binary_id, on_delete: :restrict), primary_key: true
    end

    create index(:case_facts, [:fact_id, :case_id])

    create table(:case_labels, primary_key: false) do
      add :case_id, references(:cases, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :label_id, references(:labels, type: :binary_id, on_delete: :restrict),
        primary_key: true
    end

    create index(:case_labels, [:label_id, :case_id])
  end
end
