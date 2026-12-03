defmodule RintoPMO.Repo.Migrations.CreateHabitLabels do
  use Ecto.Migration

  def change do
    create table(:labels, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :text, null: false
      add :value, :text, null: false
    end

    create unique_index(:labels, [:name, :value])

    create table(:habit_labels, primary_key: false) do
      add :habit_id, references(:habits, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :label_id, references(:labels, type: :binary_id, on_delete: :restrict),
        primary_key: true
    end

    create index(:habit_labels, [:label_id])
  end
end
