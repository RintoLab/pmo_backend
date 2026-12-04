defmodule RintoPMO.Repo.Migrations.CreateWorksetPrototypes do
  use Ecto.Migration

  def change do
    create table(:workset_prototypes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :workset_id, references(:reviews, type: :binary_id, on_delete: :delete_all), null: false
      add :title, :string, null: false
      add :entry_path, :string, size: 512, null: false
      add :ready, :boolean, default: false, null: false
      add :file_count, :integer, default: 0, null: false
      add :byte_size, :integer, default: 0, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create index(:workset_prototypes, [:workset_id])

    create table(:workset_prototype_files, primary_key: false) do
      add :prototype_id,
          references(:workset_prototypes, type: :binary_id, on_delete: :delete_all),
          primary_key: true,
          null: false

      add :path, :string, size: 512, primary_key: true, null: false
      add :bytes, :binary, null: false
    end
  end
end
