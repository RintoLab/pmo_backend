defmodule RintoPMO.Repo.Migrations.AddSkillRevisions do
  use Ecto.Migration

  def up do
    alter table(:skill_records) do
      add :current_revision_id, :binary_id
    end

    # Keep legacy artifacts intact. New roots keep content only in revisions
    # and deliberately do not use the old global artifact deduplication.
    execute """
    ALTER TABLE skill_records ALTER COLUMN name DROP NOT NULL,
      ALTER COLUMN body DROP NOT NULL, ALTER COLUMN artifact_ref DROP NOT NULL
    """

    create table(:skill_revisions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :skill_id, references(:skill_records, type: :binary_id), null: false
      add :content_seq, :bigint, null: false
      add :name, :text, null: false
      add :summary, :text
      add :body, :text, null: false
    end

    create unique_index(:skill_revisions, [:skill_id, :id])
    create unique_index(:skill_revisions, [:skill_id, :content_seq])

    execute """
    ALTER TABLE skill_records ADD CONSTRAINT skill_records_current_same_skill
      FOREIGN KEY (id, current_revision_id) REFERENCES skill_revisions (skill_id, id)
    """

    create table(:skill_revision_sources, primary_key: false) do
      add :skill_revision_id, references(:skill_revisions, type: :binary_id), primary_key: true
      add :source_id, :binary_id, primary_key: true
      add :source_revision_id, :binary_id, primary_key: true
    end

    create index(:skill_revision_sources, [:source_id, :source_revision_id])

    execute """
    ALTER TABLE skill_revision_sources ADD CONSTRAINT skill_revision_sources_exact_revision
      FOREIGN KEY (source_id, source_revision_id) REFERENCES fact_revisions (fact_id, id)
    """

    # Only the effective legacy artifact can be reconstructed. Preserve its
    # sequence without inventing missing earlier bodies or a summary.
    execute """
    INSERT INTO skill_revisions (id, skill_id, content_seq, name, body)
    SELECT gen_random_uuid(), id, content_seq, name, body
      FROM skill_records WHERE approved_at IS NOT NULL
    """

    execute """
    UPDATE skill_records s SET current_revision_id = r.id
      FROM skill_revisions r WHERE r.skill_id = s.id
    """

    # The old table holds Habit sequences, not revision UUIDs. Pin only an
    # exact confirmed match; leave unmatched metadata in the legacy table.
    execute """
    INSERT INTO skill_revision_sources (skill_revision_id, source_id, source_revision_id)
    SELECT s.current_revision_id, src.habit_id, r.id
      FROM skill_sources src
      JOIN skill_records s ON s.id = src.skill_id AND s.current_revision_id IS NOT NULL
      JOIN fact_revisions r ON r.fact_id = src.habit_id
        AND r.habit_content_seq = src.covered_content_seq AND r.status = 'confirmed'
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Skill revisions cannot be downgraded losslessly; restore a pre-migration backup"
  end
end
