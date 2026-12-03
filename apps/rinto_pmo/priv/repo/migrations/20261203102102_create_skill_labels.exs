defmodule RintoPMO.Repo.Migrations.CreateSkillLabels do
  use Ecto.Migration

  def change do
    create table(:skill_labels, primary_key: false) do
      add :skill_id, references(:skill_records, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :label_id, references(:labels, type: :binary_id, on_delete: :restrict),
        primary_key: true
    end

    create index(:skill_labels, [:label_id])
  end
end
