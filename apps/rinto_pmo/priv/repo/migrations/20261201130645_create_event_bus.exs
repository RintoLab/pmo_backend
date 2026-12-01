defmodule RintoPMO.Repo.Migrations.CreateEventBus do
  use Ecto.Migration

  def change do
    create table(:bus_receipts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :source, :text, null: false
      add :event_id, :text, null: false
      add :type, :text, null: false
      add :payload, :map, null: false
      add :digest, :binary, null: false
      add :accepted_at, :utc_datetime_usec, null: false
      # Logical references: Oban's pruner must not remove business evidence.
      add :job_id, :bigint
      add :failed, :boolean, null: false, default: false
      add :routing_error, :text
    end

    create unique_index(:bus_receipts, [:source, :event_id])

    create table(:bus_targets, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :channel, :text, null: false
      add :enabled, :boolean, null: false, default: true
    end

    create table(:bus_rules, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :source, :text, null: false
      add :type, :text, null: false
      add :target_id, references(:bus_targets, type: :uuid), null: false
      add :enabled, :boolean, null: false, default: true
    end

    create index(:bus_rules, [:source, :type], where: "enabled")

    create table(:bus_instances, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :receipt_id, references(:bus_receipts, type: :uuid), null: false
      add :result, :text, null: false
    end

    create unique_index(:bus_instances, [:receipt_id])

    create table(:bus_deliveries, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :instance_id, references(:bus_instances, type: :uuid), null: false
      add :target_id, references(:bus_targets, type: :uuid), null: false
      add :channel, :text, null: false
      add :job_id, :bigint
      add :attempts, :integer, null: false, default: 0
      add :outcome, :text, null: false, default: "pending"
      add :reason, :text
      add :uncertain, :boolean, null: false, default: false
    end

    create unique_index(:bus_deliveries, [:instance_id, :target_id])
  end
end
