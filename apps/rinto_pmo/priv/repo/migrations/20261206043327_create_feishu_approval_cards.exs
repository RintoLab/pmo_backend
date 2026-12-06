defmodule RintoPMO.Repo.Migrations.CreateFeishuApprovalCards do
  use Ecto.Migration

  def change do
    create table(:bus_approval_decisions, primary_key: false) do
      add :revision_id, :uuid, primary_key: true
      add :receipt_id, references(:bus_receipts, type: :uuid), null: false
      add :decision, :text, null: false
      add :reason, :text
    end

    create table(:bus_approval_cards, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :resource_type, :text, null: false
      add :resource_id, :uuid, null: false
      add :revision_id, :uuid, null: false
      add :target_id, references(:bus_targets, type: :uuid), null: false
      add :delivery_id, references(:bus_deliveries, type: :uuid), null: false
      add :bot_id, :uuid, null: false
      add :binding_version, :bigint, null: false
      add :kind, :text, null: false
      add :legacy, :boolean, null: false, default: false
      add :message_id, :text

      add :decision_revision_id,
          references(:bus_approval_decisions, column: :revision_id, type: :uuid)

      add :job_id, :bigint
      add :job_attempt, :integer, null: false, default: 0
      add :attempts, :integer, null: false, default: 0
      add :state, :text, null: false, default: "reserved"
      add :reason, :text
      add :uncertain, :boolean, null: false, default: false
    end

    create unique_index(:bus_approval_cards, [:delivery_id])
    create unique_index(:bus_approval_cards, [:target_id, :message_id])
    create index(:bus_approval_cards, [:revision_id])

    create unique_index(
             :bus_approval_cards,
             [:resource_type, :resource_id, :revision_id, :target_id],
             name: :bus_approval_cards_one_send_per_binding,
             where: "NOT legacy"
           )

    create index(:bus_receipts, ["(payload->>'resource_id')"],
             name: :bus_receipts_approval_candidates,
             where:
               "source = 'pmo' AND type IN ('fact.created', 'fact.updated', 'habit.created', 'habit.updated')"
           )
  end
end
