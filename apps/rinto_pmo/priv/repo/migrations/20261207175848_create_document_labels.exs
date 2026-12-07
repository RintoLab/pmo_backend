defmodule RintoPMO.Repo.Migrations.CreateDocumentLabels do
  use Ecto.Migration

  def change do
    create table(:document_labels, primary_key: false) do
      add :document_id, references(:documents, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :label_id, references(:labels, type: :binary_id, on_delete: :restrict),
        primary_key: true
    end

    create index(:document_labels, [:label_id, :document_id])
  end
end
