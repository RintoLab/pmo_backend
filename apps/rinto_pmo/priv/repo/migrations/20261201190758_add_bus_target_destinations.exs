defmodule RintoPMO.Repo.Migrations.AddBusTargetDestinations do
  use Ecto.Migration

  def change do
    alter table(:bus_targets) do
      add :destination, :binary
      add :host, :text
      add :bot_id, references(:notify_bots, type: :uuid)
      add :binding_version, :integer
    end

    create unique_index(:bus_targets, [:bot_id, :binding_version], where: "enabled")
  end
end
