defmodule RintoPMO.Repo.Migrations.IndexApprovalSyncReport do
  use Ecto.Migration

  def change do
    create index(:bus_approval_decisions, [:receipt_id])

    create index(:bus_approval_cards, [:decision_revision_id],
             where: "decision_revision_id IS NOT NULL"
           )
  end
end
