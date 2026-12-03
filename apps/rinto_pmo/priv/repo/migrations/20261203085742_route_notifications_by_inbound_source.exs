defmodule RintoPMO.Repo.Migrations.RouteNotificationsByInboundSource do
  use Ecto.Migration

  def up do
    alter table(:bus_inbound_webhooks) do
      add :name, :text
    end

    execute("UPDATE bus_inbound_webhooks SET name = 'Gitea ' || left(id::text, 8)")

    alter table(:bus_inbound_webhooks) do
      modify :name, :text, null: false
    end

    # NULL retains type-level matching on old rules and unknown instance on old receipts.
    alter table(:bus_rules) do
      add :inbound_webhook_id, references(:bus_inbound_webhooks, type: :uuid)
    end

    alter table(:bus_receipts) do
      add :inbound_webhook_id, references(:bus_inbound_webhooks, type: :uuid)
    end
  end

  def down do
    # Dropping selectors from a live rule would silently widen it to every source.
    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM bus_rules WHERE inbound_webhook_id IS NOT NULL) THEN
        RAISE EXCEPTION 'Cannot roll back while notification rules select concrete sources';
      END IF;
    END $$;
    """)

    alter table(:bus_receipts) do
      remove :inbound_webhook_id
    end

    alter table(:bus_rules) do
      remove :inbound_webhook_id
    end

    alter table(:bus_inbound_webhooks) do
      remove :name
    end
  end
end
