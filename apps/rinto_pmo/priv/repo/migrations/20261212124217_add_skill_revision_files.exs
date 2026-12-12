defmodule RintoPMO.Repo.Migrations.AddSkillRevisionFiles do
  use Ecto.Migration

  def change do
    create table(:skill_revision_files, primary_key: false) do
      add :skill_revision_id, references(:skill_revisions, type: :binary_id), primary_key: true
      add :path, :text, primary_key: true
      add :normalized_path, :text, null: false
      add :content, :text, null: false
    end

    create unique_index(:skill_revision_files, [:skill_revision_id, :normalized_path],
             name: :skill_revision_files_revision_normalized_path_index
           )

    create constraint(:skill_revision_files, :skill_revision_files_path_bytes,
             check: "octet_length(path) BETWEEN 1 AND 512"
           )

    create constraint(:skill_revision_files, :skill_revision_files_normalized_path_nonempty,
             check: "octet_length(normalized_path) >= 1"
           )

    create constraint(:skill_revision_files, :skill_revision_files_not_root_skill_md,
             check: "normalized_path <> 'skill.md' AND normalized_path NOT LIKE 'skill.md/%'"
           )
  end
end
