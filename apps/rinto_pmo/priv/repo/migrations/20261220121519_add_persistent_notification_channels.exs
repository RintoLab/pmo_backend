defmodule RintoPMO.Repo.Migrations.AddPersistentNotificationChannels do
  use Ecto.Migration

  def change do
    create unique_index(:bus_targets, [~s(name COLLATE "C")],
             where: "channel = 'persistent'",
             name: :bus_targets_persistent_name_unique
           )

    create table(:bus_channel_messages, primary_key: false) do
      add :channel_id, references(:bus_targets, type: :uuid), primary_key: true
      add :seq, :bigint, primary_key: true
      add :delivery_id, references(:bus_deliveries, type: :uuid), null: false
      add :read_at, :utc_datetime_usec
    end

    create constraint(:bus_channel_messages, :bus_channel_messages_positive_seq, check: "seq > 0")
    create unique_index(:bus_channel_messages, [:delivery_id])
  end
end
