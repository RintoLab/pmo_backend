defmodule RintoPMO.Repo.Migrations.DropSkillTables do
  use Ecto.Migration

  def up do
    drop table(:skill_revision_files)
    drop table(:skill_revision_sources)
    execute "ALTER TABLE skill_records DROP CONSTRAINT skill_records_current_same_skill"
    drop table(:skill_revisions)
    drop table(:skill_labels)
    drop table(:skill_sources)
    drop table(:skill_records)
  end

  def down do
    raise Ecto.MigrationError,
      message: "Skill tables were permanently dropped in RINTO-45 and cannot be rolled back."
  end
end
