defmodule RintoPMO.Repo.Migrations.CutOverKnowledgeLibrary do
  use Ecto.Migration

  def up do
    # The installation does not need legacy knowledge data migrated. Fail closed
    # if it actually has incompatible rows, rather than rewriting or deleting them.
    execute "LOCK TABLE habits, project_facts, skill_records, skill_sources IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM project_facts WHERE project_id IS NOT NULL OR actor_id IS NULL)
        OR EXISTS (SELECT 1 FROM habits WHERE actor_id IS NULL)
        OR EXISTS (SELECT 1 FROM skill_records WHERE actor_id IS NULL OR body IS NULL)
        OR EXISTS (SELECT 1 FROM skill_sources WHERE covered_content_seq IS NULL)
      THEN
        RAISE EXCEPTION 'Knowledge cutover requires no legacy knowledge rows; no rows were changed';
      END IF;
    END $$;
    """

    for table <- [:habits, :project_facts, :skill_records] do
      execute "ALTER TABLE #{table} ALTER COLUMN actor_id SET NOT NULL"
    end

    execute "ALTER TABLE skill_records ALTER COLUMN body SET NOT NULL"
    execute "ALTER TABLE skill_sources ALTER COLUMN covered_content_seq SET NOT NULL"

    alter table(:project_facts) do
      remove :project_id
    end

    rename table(:project_facts), to: table(:facts)
  end

  def down do
    rename table(:facts), to: table(:project_facts)

    alter table(:project_facts) do
      add :project_id, references(:projects, type: :binary_id)
    end

    create index(:project_facts, [:project_id, :id])

    for table <- [:habits, :project_facts, :skill_records] do
      execute "ALTER TABLE #{table} ALTER COLUMN actor_id DROP NOT NULL"
    end

    execute "ALTER TABLE skill_records ALTER COLUMN body DROP NOT NULL"
    execute "ALTER TABLE skill_sources ALTER COLUMN covered_content_seq DROP NOT NULL"
  end
end
