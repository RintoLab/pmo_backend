defmodule RintoPMO.Repo.Migrations.RetireLegacyBlockProposals do
  use Ecto.Migration

  def up do
    drop table(:block_proposals)
  end

  def down do
    raise Ecto.MigrationError,
          "the retired proposal state machine cannot be restored from diff snapshots"
  end
end
