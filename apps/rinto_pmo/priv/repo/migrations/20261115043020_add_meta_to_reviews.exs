defmodule RintoPMO.Repo.Migrations.AddMetaToReviews do
  use Ecto.Migration

  def change do
    alter table(:reviews) do
      add :meta, :jsonb, default: fragment("'{}'::jsonb")
    end
  end
end
