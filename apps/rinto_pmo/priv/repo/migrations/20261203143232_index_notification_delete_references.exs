defmodule RintoPMO.Repo.Migrations.IndexNotificationDeleteReferences do
  use Ecto.Migration

  def change do
    create index(:bus_rules, [:inbound_webhook_id], where: "inbound_webhook_id IS NOT NULL")
    create index(:bus_receipts, [:inbound_webhook_id], where: "inbound_webhook_id IS NOT NULL")
    create index(:bus_targets, [:logical_id], where: "logical_id IS NOT NULL")
  end
end
