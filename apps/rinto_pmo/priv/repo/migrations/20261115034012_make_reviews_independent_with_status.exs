defmodule RintoPMO.Repo.Migrations.MakeReviewsIndependentWithStatus do
  use Ecto.Migration

  def change do
    drop index(:reviews, [:project_id, :updated_at])

    alter table(:reviews) do
      remove :project_id
      add :status, :string, null: false, default: "open"
    end

    create constraint(:reviews, :reviews_status_valid, check: "status IN ('open', 'completed')")
    create index(:reviews, [:status, :updated_at])
  end
end
