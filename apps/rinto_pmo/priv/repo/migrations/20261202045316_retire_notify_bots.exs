defmodule RintoPMO.Repo.Migrations.RetireNotifyBots do
  use Ecto.Migration

  def change do
    alter table(:notify_bots) do
      add :deleted_at, :utc_datetime_usec
    end

    create index(:bus_rules, [:target_id])
    create index(:bus_deliveries, [:target_id])
    create index(:notify_deliveries, [:bot_id])
  end
end
