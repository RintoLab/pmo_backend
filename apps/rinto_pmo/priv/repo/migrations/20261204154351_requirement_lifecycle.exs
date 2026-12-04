defmodule RintoPMO.Repo.Migrations.RequirementLifecycle do
  use Ecto.Migration

  def up do
    execute("""
    LOCK TABLE requirements IN ACCESS EXCLUSIVE MODE;
    """)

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
      add :scope_revision, :bigint, default: 1, null: false
    end

    create constraint(:requirements, :requirements_status_check,
             check:
               "status IN ('waiting_analysis', 'analyzing', 'waiting_execution', 'executing', 'waiting_acceptance', 'accepting', 'completed', 'cancelled')"
           )

    create table(:requirement_status_entries, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :requirement_id, references(:requirements, type: :uuid, on_delete: :restrict),
        null: false

      add :actor_id, references(:actors, type: :uuid, on_delete: :restrict)
      add :sequence, :bigint, null: false
      add :scope_revision, :bigint, null: false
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

    create table(:requirement_estimate_requests, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :requirement_id, references(:requirements, type: :uuid, on_delete: :restrict),
        null: false

      add :requested_by, references(:actors, type: :uuid, on_delete: :restrict), null: false
      add :estimated_by, references(:actors, type: :uuid, on_delete: :restrict)
      add :kind, :string, null: false
      add :state, :string, null: false
      add :attempt, :integer, null: false
      add :scope_revision, :bigint, null: false
      add :status_sequence, :bigint, null: false
      add :cutoff_at, :utc_datetime_usec, null: false
      add :effective_microseconds, :bigint, null: false
      add :input, :map, null: false
      add :result, :map
      add :current_at_submission, :boolean
      add :resolved_at, :utc_datetime_usec
      add :failure_reason, :text
    end

    create index(:requirement_estimate_requests, [:requirement_id, :cutoff_at])

    create unique_index(:requirement_estimate_requests, [:requirement_id],
             where: "kind = 'initial'",
             name: :one_initial_estimate_request
           )

    create unique_index(:requirement_estimate_requests, [:requirement_id],
             where: "state = 'pending'",
             name: :one_pending_estimate_request
           )
  end

  def down do
    raise "RINTO-125 schema must be retained on rollback to preserve status logs and estimates"
  end
end
