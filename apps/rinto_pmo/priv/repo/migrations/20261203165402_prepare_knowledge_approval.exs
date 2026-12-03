defmodule RintoPMO.Repo.Migrations.PrepareKnowledgeApproval do
  use Ecto.Migration

  def up do
    for {table, column} <- [
          {:habits, :registered_via},
          {:project_facts, :registered_via},
          {:skill_records, :recorded_via}
        ] do
      alter table(table) do
        add :actor_id, references(:actors, type: :binary_id)
      end

      # No inference from the owner, project, later actions, or a caller-provided
      # source reference. An exact directory match to the server-stamped MCP actor
      # is the only historical evidence accepted here. Unresolved rows remain NULL.
      execute """
      UPDATE #{table} AS resource
      SET actor_id = actor.id
      FROM actors AS actor
      WHERE actor.source = 'multica'
        AND resource.#{column}->>'channel' = 'mcp'
        AND resource.#{column}->>'actor_id' = actor.id::text
      """
    end

    # The old column and indexes stay during application cutover; global facts
    # always leave it NULL. Do not rewrite the legacy request scopes.
    execute "ALTER TABLE project_facts ALTER COLUMN project_id DROP NOT NULL"

    alter table(:habits) do
      add :content_seq, :bigint, null: false, default: 1
      add :last_confirmed_content_seq, :bigint
      add :embedding, :vector, size: 1024
      add :embedding_retry_at, :utc_datetime_usec
    end

    execute "UPDATE habits SET last_confirmed_content_seq = 1 WHERE confirmed_at IS NOT NULL"

    create index(:habits, [:embedding_retry_at, :id],
             where: "embedding IS NULL AND confirmed_at IS NOT NULL AND archived_at IS NULL"
           )

    alter table(:skill_records) do
      add :content_seq, :bigint, null: false, default: 1
      add :body, :text
      add :approved_at, :utc_datetime_usec
      add :approved_by, references(:actors, type: :binary_id)
    end

    alter table(:skill_sources) do
      add :covered_content_seq, :bigint
      add :fully_covered, :boolean, null: false, default: false
    end

    create table(:knowledge_changes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :resource_type, :text, null: false
      add :resource_id, :binary_id, null: false
      add :action, :text, null: false
      add :version, :map, null: false
      add :performed_at, :utc_datetime_usec, null: false
      add :operator_id, references(:actors, type: :binary_id)
      add :channel, :text, null: false
      add :channel_subject, :text
    end

    create index(:knowledge_changes, [:resource_type, :resource_id, :performed_at, :id])
  end

  def down do
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM knowledge_changes) THEN
        RAISE EXCEPTION 'Refusing to drop knowledge history and content versions';
      END IF;
    END $$;
    """

    # Refuse rollback rather than deleting project-free facts or inventing a project.
    execute "ALTER TABLE project_facts ALTER COLUMN project_id SET NOT NULL"
    drop table(:knowledge_changes)

    alter table(:skill_sources) do
      remove :covered_content_seq
      remove :fully_covered
    end

    alter table(:skill_records) do
      remove :content_seq
      remove :body
      remove :approved_at
      remove :approved_by
    end

    drop index(:habits, [:embedding_retry_at, :id])

    alter table(:habits) do
      remove :content_seq
      remove :last_confirmed_content_seq
      remove :embedding
      remove :embedding_retry_at
    end

    for table <- [:habits, :project_facts, :skill_records] do
      alter table(table) do
        remove :actor_id
      end
    end
  end
end
