defmodule RintoPMO.Repo.Migrations.PersistRequirementScheduleAllocations do
  use Ecto.Migration

  def up do
    # A v1.1 intent does not record the committed day allocation or the
    # user's insertion order. Do not guess an order or silently regenerate it.
    execute """
    LOCK TABLE requirements IN SHARE ROW EXCLUSIVE MODE;
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM requirements WHERE planned_start_on IS NOT NULL) THEN
        RAISE EXCEPTION 'RINTO-131: existing v1.1 requirement schedule intents; review the old and proposed allocations before migration';
      END IF;
    END $$;
    """

    create table(:requirement_schedule_allocations, primary_key: false) do
      add :requirement_id, references(:requirements, type: :uuid, on_delete: :delete_all),
        primary_key: true,
        null: false

      add :day, :date, primary_key: true, null: false
      add :minutes, :integer, null: false
    end

    create index(:requirement_schedule_allocations, [:day])

    create constraint(:requirement_schedule_allocations, :schedule_minutes_nonnegative,
             check: "minutes >= 0"
           )
  end

  def down do
    # Reverting to dynamic placement would likewise move commitments.
    execute """
    LOCK TABLE requirement_schedule_allocations IN SHARE ROW EXCLUSIVE MODE;
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM requirement_schedule_allocations) THEN
        RAISE EXCEPTION 'RINTO-131: cannot replace persisted allocations with the previous dynamic plan';
      END IF;
    END $$;
    """

    drop table(:requirement_schedule_allocations)
  end
end
