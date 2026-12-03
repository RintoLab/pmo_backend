defmodule RintoPMO.Repo.Migrations.AddAvatarUrlToActors do
  use Ecto.Migration

  def change do
    alter table(:actors) do
      add :avatar_url, :text
    end
  end
end
