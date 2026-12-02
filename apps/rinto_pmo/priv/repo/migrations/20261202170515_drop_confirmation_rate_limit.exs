defmodule RintoPMO.Repo.Migrations.DropConfirmationRateLimit do
  use Ecto.Migration

  def up do
    drop table(:confirmation_rate_limit)
  end

  def down do
    create table(:confirmation_rate_limit, primary_key: false) do
      add :actor_id, references(:actors, type: :binary_id), primary_key: true
      add :window_started_at, :utc_datetime_usec, null: false
      add :attempts, :integer, null: false
    end
  end
end
