defmodule RintoPMO.Repo.Migrations.AddNotificationRulesAndAttempts do
  use Ecto.Migration

  def change do
    create table(:notification_rules, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :enabled, :boolean, null: false
    end

    alter table(:bus_rules) do
      add :rule_id, references(:notification_rules, type: :uuid)
    end

    create index(:bus_rules, [:rule_id])

    alter table(:bus_instances) do
      add :triggered_at, :utc_datetime_usec
    end

    alter table(:bus_deliveries) do
      add :rule_id, references(:notification_rules, type: :uuid)
      add :attempt_offset, :integer, null: false, default: 0
    end

    drop unique_index(:bus_deliveries, [:instance_id, :target_id])

    create unique_index(:bus_deliveries, [:instance_id, :target_id],
             where: "rule_id IS NULL",
             name: :bus_legacy_delivery_key
           )

    create unique_index(:bus_deliveries, [:rule_id, :instance_id, :target_id])

    create table(:bus_attempts, primary_key: false) do
      add :delivery_id, references(:bus_deliveries, type: :uuid), primary_key: true
      add :number, :integer, primary_key: true
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      add :state, :text, null: false
      add :reason, :text
      add :detail, :map
    end

    alter table(:bus_targets) do
      add :logical_id, references(:bus_targets, type: :uuid)
      add :current, :boolean, default: true, null: false
      add :name, :text
      add :last_test, :map
    end

    create unique_index(:bus_targets, ["COALESCE(logical_id, id)"],
             where: "current",
             name: :bus_current_target_version
           )
  end
end
