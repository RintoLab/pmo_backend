defmodule RintoPMO.Repo.Migrations.RequirementLifecycle do
  use Ecto.Migration

  def up do
    execute("LOCK TABLE requirements IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM requirements) THEN
        RAISE EXCEPTION 'RINTO-125 cutover requires an empty requirements table (including archives); nothing was deleted';
      END IF;
    END
    $$;
    """)

    drop constraint(:requirements, :requirements_status_check)

    alter table(:requirements) do
      modify :status, :string, default: "waiting_analysis", null: false
      add :status_sequence, :bigint, default: 1, null: false
      add :estimate_optimistic, :integer
      add :estimate_likely, :integer
      add :estimate_pessimistic, :integer
      add :estimate_difficulty, :integer
    end

    create constraint(:requirements, :requirements_status_check,
             check:
               "status IN ('waiting_analysis', 'analyzing', 'waiting_execution', 'executing', 'waiting_acceptance', 'accepting', 'completed', 'cancelled')"
           )

    create constraint(:requirements, :requirements_estimate_check,
             check: """
             num_nonnulls(estimate_optimistic, estimate_likely, estimate_pessimistic, estimate_difficulty) = 0
             OR (
               num_nonnulls(estimate_optimistic, estimate_likely, estimate_pessimistic, estimate_difficulty) = 4
               AND 0 <= estimate_optimistic
               AND estimate_optimistic <= estimate_likely
               AND estimate_likely <= estimate_pessimistic
               AND estimate_difficulty IN (1, 2, 3, 5, 8, 13, 21)
             )
             """
           )

    create table(:requirement_status_entries, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :requirement_id, references(:requirements, type: :uuid, on_delete: :restrict),
        null: false

      add :actor_id, references(:actors, type: :uuid, on_delete: :restrict)
      add :sequence, :bigint, null: false
      add :from_status, :string
      add :to_status, :string, null: false
      add :occurred_at, :utc_datetime_usec, null: false
      add :source, :string, null: false
      add :command_id, :uuid
      add :review_evidence, :map
      add :leaf_at_transition, :boolean, null: false
    end

    create unique_index(:requirement_status_entries, [:requirement_id, :sequence])
    create unique_index(:requirement_status_entries, [:requirement_id, :command_id])
  end

  def down do
    raise "RINTO-125 schema must be retained on rollback to preserve status logs and estimates"
  end
end
