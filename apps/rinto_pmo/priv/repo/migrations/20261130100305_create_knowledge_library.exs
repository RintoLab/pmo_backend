defmodule RintoPMO.Repo.Migrations.CreateKnowledgeLibrary do
  use Ecto.Migration

  def change do
    create table(:habits, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :body, :text, null: false
      add :reference, :text
      add :registered_at, :utc_datetime_usec, null: false
      add :registered_via, :map, null: false
      add :confirmed_at, :utc_datetime_usec
      add :confirmed_by, references(:actors, type: :binary_id)
      add :archived_at, :utc_datetime_usec
      add :archived_by, references(:actors, type: :binary_id)
      add :archived_via, :map
    end

    create index(:habits, [:confirmed_at, :id],
             where: "confirmed_at IS NOT NULL AND archived_at IS NULL"
           )

    create table(:skill_records, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :text, null: false
      add :artifact_ref, :text, null: false
      add :recorded_at, :utc_datetime_usec, null: false
      add :recorded_via, :map, null: false
    end

    create unique_index(:skill_records, [:artifact_ref])

    create table(:skill_sources, primary_key: false) do
      add :skill_id, references(:skill_records, type: :binary_id), primary_key: true
      add :habit_id, references(:habits, type: :binary_id), primary_key: true
      add :recorded_at, :utc_datetime_usec, null: false
      add :recorded_via, :map, null: false
    end

    create index(:skill_sources, [:habit_id])

    create table(:project_facts, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :project_id, references(:projects, type: :binary_id), null: false
      add :subject, :text, null: false
      add :applies_to, :text
      add :registered_at, :utc_datetime_usec, null: false
      add :registered_via, :map, null: false
      add :archived_at, :utc_datetime_usec
      add :archived_by, references(:actors, type: :binary_id)
      add :archived_via, :map
    end

    create index(:project_facts, [:project_id, :id])

    create table(:fact_revisions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :fact_id, references(:project_facts, type: :binary_id), null: false
      add :base_revision_id, :binary_id
      add :statement, :text, null: false
      add :evidence, :text
      add :proposed_at, :utc_datetime_usec, null: false
      add :proposed_via, :map, null: false
      add :confirmed_at, :utc_datetime_usec
      add :confirmed_by, references(:actors, type: :binary_id)
      add :embedding, :vector, size: 1024
      add :embedding_failures, :integer, null: false, default: 0
      add :embedding_retry_at, :utc_datetime_usec
    end

    create unique_index(:fact_revisions, [:fact_id, :id])
    create index(:fact_revisions, [:embedding_retry_at, :id], where: "embedding IS NULL")

    execute(
      """
      ALTER TABLE fact_revisions ADD CONSTRAINT fact_revisions_base_same_fact
      FOREIGN KEY (fact_id, base_revision_id) REFERENCES fact_revisions (fact_id, id)
      """,
      "ALTER TABLE fact_revisions DROP CONSTRAINT fact_revisions_base_same_fact"
    )

    alter table(:project_facts) do
      add :current_revision_id, :binary_id
    end

    execute(
      """
      ALTER TABLE project_facts ADD CONSTRAINT project_facts_current_same_fact
      FOREIGN KEY (id, current_revision_id) REFERENCES fact_revisions (fact_id, id)
      """,
      "ALTER TABLE project_facts DROP CONSTRAINT project_facts_current_same_fact"
    )

    create table(:knowledge_requests, primary_key: false) do
      add :operation, :text, primary_key: true
      add :scope, :text, primary_key: true
      add :request_id, :text, primary_key: true
      add :fingerprint, :binary, null: false
      add :result, :map
    end

    create table(:confirmation_rate_limit, primary_key: false) do
      add :actor_id, references(:actors, type: :binary_id), primary_key: true
      add :window_started_at, :utc_datetime_usec, null: false
      add :attempts, :integer, null: false
    end
  end
end
