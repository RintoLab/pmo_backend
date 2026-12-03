defmodule RintoPMO.Repo.Migrations.CreateFactLabels do
  use Ecto.Migration

  def change do
    create table(:fact_labels, primary_key: false) do
      add :fact_id, references(:project_facts, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :label_id, references(:labels, type: :binary_id, on_delete: :restrict),
        primary_key: true
    end

    create index(:fact_labels, [:label_id])
  end
end
