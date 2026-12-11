defmodule RintoPMO.Repo.Migrations.InitializeRequirementStatuses do
  use Ecto.Migration

  @statuses "'backlog', 'in_design', 'todo', 'in_progress', 'done', 'failed', 'cancelled'"

  def up do
    execute("LOCK TABLE requirements IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM requirements) THEN
        RAISE EXCEPTION 'RINTO-266 cutover requires an empty requirements table (including archives); nothing was deleted';
      END IF;
    END
    $$;
    """)

    drop constraint(:requirements, :requirements_status_check)

    alter table(:requirements) do
      modify :status, :string, default: "backlog", null: false
    end

    alter table(:requirement_status_entries) do
      remove :review_evidence
      add :reported_minutes, :integer
    end

    create constraint(:requirements, :requirements_status_check,
             check: "status IN (#{@statuses})"
           )

    create constraint(:requirement_status_entries, :requirement_status_entries_from_status_check,
             check: "from_status IN (#{@statuses})"
           )

    create constraint(:requirement_status_entries, :requirement_status_entries_to_status_check,
             check: "to_status IN (#{@statuses})"
           )

    create constraint(:requirement_status_entries, :requirement_status_entries_source_check,
             check: "source IN ('rest', 'mcp', 'internal')"
           )
  end
end
