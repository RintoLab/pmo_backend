defmodule RintoPMO.Repo.Migrations.CreateReviews do
  use Ecto.Migration

  def change do
    create table(:reviews, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :project_id, references(:projects, type: :binary_id, on_delete: :restrict), null: false
      add :title, :string, null: false
      add :description, :text, null: false, default: ""
      add :archived_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:reviews, [:project_id, :updated_at])

    create table(:review_documents, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :review_id, references(:reviews, type: :binary_id, on_delete: :restrict), null: false
      add :title, :string, null: false
      add :markdown, :text, null: false, default: ""
      add :version, :integer, null: false, default: 1
      timestamps(type: :utc_datetime_usec)
    end

    create index(:review_documents, [:review_id, :inserted_at])
    create constraint(:review_documents, :review_documents_version_positive, check: "version > 0")

    create table(:review_document_revisions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :document_id, references(:review_documents, type: :binary_id, on_delete: :restrict),
        null: false

      add :title, :string, null: false
      add :markdown, :text, null: false
      add :version, :integer, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:review_document_revisions, [:document_id, :version])
  end
end
