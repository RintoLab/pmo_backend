defmodule RintoPMO.Repo.Migrations.AddGiteaCardAssociations do
  use Ecto.Migration

  def change do
    alter table(:bus_receipts) do
      add :card_version, :integer
      add :card_context, :map
      add :card_browser_base, :text
    end

    alter table(:bus_deliveries) do
      add :job_attempt, :integer
    end

    create table(:bus_gitea_cards, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :inbound_webhook_id, references(:bus_inbound_webhooks, type: :uuid), null: false
      add :repository, :text, null: false
      add :run_id, :numeric, null: false
      add :run_attempt, :numeric, null: false
      add :rule_scope, :uuid
      add :target_version_id, references(:bus_targets, type: :uuid), null: false
      add :start_delivery_id, references(:bus_deliveries, type: :uuid)
      add :complete_delivery_id, references(:bus_deliveries, type: :uuid)
      add :message_id, :text
      add :terminal_mode, :text
      add :terminal_context, :map
    end

    create unique_index(
             :bus_gitea_cards,
             [
               :inbound_webhook_id,
               :repository,
               :run_id,
               :run_attempt,
               :rule_scope,
               :target_version_id
             ],
             nulls_distinct: false,
             name: :bus_gitea_card_key
           )

    create index(:bus_gitea_cards, [:target_version_id])
    create unique_index(:bus_gitea_cards, [:start_delivery_id])
    create unique_index(:bus_gitea_cards, [:complete_delivery_id])

    # A code rollback must retain v2 evidence and never turn old workers loose on it.
    execute(
      "SELECT 1",
      """
      DO $$ BEGIN
        IF EXISTS (SELECT 1 FROM bus_receipts WHERE card_version IS NOT NULL)
           OR EXISTS (SELECT 1 FROM bus_gitea_cards) THEN
          RAISE EXCEPTION 'Cannot drop Gitea card schema with versioned receipts or card associations';
        END IF;
      END $$;
      """
    )
  end
end
