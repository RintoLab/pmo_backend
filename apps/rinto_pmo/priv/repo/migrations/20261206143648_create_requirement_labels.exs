defmodule RintoPMO.Repo.Migrations.CreateRequirementLabels do
  use Ecto.Migration

  def change do
    create table(:requirement_labels, primary_key: false) do
      add :requirement_id, references(:requirements, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :label_id, references(:labels, type: :binary_id, on_delete: :restrict),
        primary_key: true
    end

    create index(:requirement_labels, [:label_id, :requirement_id])
  end
end
