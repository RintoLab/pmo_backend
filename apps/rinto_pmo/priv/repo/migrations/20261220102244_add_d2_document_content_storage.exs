defmodule RintoPMO.Repo.Migrations.AddD2DocumentContentStorage do
  use Ecto.Migration

  def up do
    document_metadata()
    version_and_block_constraints()
    working_state_constraints()
    chunk_storage()
    revision_events()
  end

  defp document_metadata do
    create table(:document_categories, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :text, null: false
      add :position, :integer, null: false, default: 0
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:document_categories, :document_categories_name_not_blank,
             check: "name ~ '[^[:space:]]'"
           )

    create constraint(:document_categories, :document_categories_position_non_negative,
             check: "position >= 0"
           )

    create unique_index(:document_categories, ["lower(btrim(name))"],
             name: :document_categories_normalized_name_index
           )

    alter table(:documents) do
      add :is_native, :boolean, null: false, default: true
      add :content_format, :text, null: false, default: "legacy"
      add :locked, :boolean
      add :scope_binding_id, :binary_id
      add :category_id, references(:document_categories, type: :binary_id, on_delete: :restrict)
    end

    create unique_index(:documents, [:is_native, :id])
    create index(:documents, [:category_id])

    create constraint(:documents, :documents_content_scope_check,
             check: """
             CASE WHEN NOT is_native THEN
               content_format = 'blocks_v2' AND requirement_id IS NULL AND category_id IS NULL
               AND locked IS NULL AND status IS NULL AND kind IS NULL AND NOT pin
               AND scope_binding_id IS NULL
             WHEN content_format = 'legacy' THEN
               category_id IS NULL AND locked IS NULL AND status IS NOT NULL AND kind IS NOT NULL
             WHEN content_format = 'blocks_v2' AND requirement_id IS NOT NULL THEN
               scope_binding_id IS NOT NULL AND category_id IS NULL AND locked IS NULL
               AND status IS NOT NULL AND kind IS NOT NULL
             WHEN content_format = 'blocks_v2' THEN
               scope_binding_id IS NOT NULL AND locked IS NOT NULL AND status IS NULL AND kind IS NULL
             ELSE false END
             """
           )

    execute "ALTER TABLE documents ALTER COLUMN status DROP NOT NULL, ALTER COLUMN status DROP DEFAULT"

    execute "ALTER TABLE documents ALTER COLUMN kind DROP NOT NULL, ALTER COLUMN kind DROP DEFAULT"

    execute """
    CREATE FUNCTION documents_reject_native_change() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF OLD.is_native IS DISTINCT FROM NEW.is_native THEN
        RAISE check_violation USING CONSTRAINT = 'documents_is_native_immutable',
          MESSAGE = 'document identity cannot change between native and dedicated';
      END IF;
      RETURN NEW;
    END;
    $$
    """

    execute """
    CREATE TRIGGER documents_native_immutable BEFORE UPDATE OF is_native ON documents
      FOR EACH ROW EXECUTE FUNCTION documents_reject_native_change()
    """
  end

  defp version_and_block_constraints do
    alter table(:document_revisions) do
      add :creator_id, references(:actors, type: :binary_id, on_delete: :restrict)
    end

    create unique_index(:document_revisions, [:document_id, :id])

    execute """
    ALTER TABLE document_revisions ADD CONSTRAINT document_revisions_parent_scope_fkey
      FOREIGN KEY (document_id, parent_id) REFERENCES document_revisions (document_id, id)
    """

    # A null legacy title marks revisions whose title lives exclusively in a
    # block. No creator is inferred for old rows or required from old writers.
    create constraint(:document_revisions, :document_revisions_content_source_check,
             check: "title IS NOT NULL OR creator_id IS NOT NULL"
           )

    create unique_index(:document_revisions, [:document_id],
             where: "parent_id IS NULL AND title IS NULL",
             name: :document_revisions_one_d2_root
           )

    execute "ALTER TABLE document_revisions ALTER COLUMN title DROP NOT NULL"

    alter table(:document_blocks) do
      add :role, :text
    end

    create unique_index(:document_blocks, [:revision_id, :id])

    create unique_index(:document_blocks, [:revision_id],
             where: "role = 'title'",
             name: :document_blocks_one_title
           )

    create constraint(:document_blocks, :document_blocks_role_position_check,
             check: """
             CASE role WHEN 'title' THEN position = 0 AND strpos(content, chr(10)) = 0
                                                         AND strpos(content, chr(13)) = 0
               WHEN 'body' THEN position > 0
               ELSE role IS NULL
             END
             """
           )
  end

  defp working_state_constraints do
    create constraint(:document_working_copies, :document_working_copies_version_positive,
             check: "version > 0"
           )

    execute """
    ALTER TABLE document_working_copies ADD CONSTRAINT document_working_copies_base_scope_fkey
      FOREIGN KEY (document_id, base_revision_id) REFERENCES document_revisions (document_id, id)
      ON DELETE CASCADE
    """

    alter table(:document_change_snapshots) do
      # No FK to the draft: fixed discussions outlive draft retirement.
      add :source_copy_id, :binary_id
      add :source_copy_version, :integer
    end

    create constraint(:document_change_snapshots, :document_change_snapshots_source_check,
             check: """
             CASE WHEN source_copy_id IS NULL THEN source_copy_version IS NULL
               ELSE source_copy_version IS NOT NULL AND source_copy_version > 0
             END
             """
           )

    execute """
    ALTER TABLE document_change_snapshots
      ADD CONSTRAINT document_change_snapshots_base_scope_fkey
        FOREIGN KEY (document_id, base_revision_id) REFERENCES document_revisions (document_id, id)
        ON DELETE CASCADE,
      ADD CONSTRAINT document_change_snapshots_publication_scope_fkey
        FOREIGN KEY (document_id, published_revision_id)
        REFERENCES document_revisions (document_id, id) ON DELETE SET NULL (published_revision_id)
    """
  end

  defp chunk_storage do
    create table(:document_chunk_indexes, primary_key: false) do
      add :revision_id, :binary_id, primary_key: true
      add :index_profile, :text, primary_key: true
      add :state, :text, null: false, default: "building"
    end

    execute """
    ALTER TABLE document_chunk_indexes ADD CONSTRAINT document_chunk_indexes_revision_id_fkey
      FOREIGN KEY (revision_id) REFERENCES document_revisions (id) ON DELETE CASCADE
    """

    create constraint(:document_chunk_indexes, :document_chunk_indexes_state_check,
             check: "state IN ('building','ready','failed')"
           )

    create table(:document_chunks, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :document_id, :binary_id, null: false
      add :revision_id, :binary_id, null: false
      add :document_block_id, :binary_id, null: false
      add :start_byte, :integer, null: false
      add :end_byte, :integer, null: false
      add :index_profile, :text, null: false
      add :embedding, :vector, size: 1024
    end

    execute """
    ALTER TABLE document_chunks
      ADD CONSTRAINT document_chunks_document_revision_fkey
        FOREIGN KEY (document_id, revision_id) REFERENCES document_revisions (document_id, id)
        ON DELETE CASCADE,
      ADD CONSTRAINT document_chunks_revision_block_fkey
        FOREIGN KEY (revision_id, document_block_id) REFERENCES document_blocks (revision_id, id)
        ON DELETE CASCADE,
      ADD CONSTRAINT document_chunks_profile_fkey
        FOREIGN KEY (revision_id, index_profile) REFERENCES document_chunk_indexes (revision_id, index_profile)
        ON DELETE CASCADE
    """

    create index(:document_chunks, [:revision_id, :index_profile])

    create unique_index(
             :document_chunks,
             [:document_block_id, :index_profile, :start_byte, :end_byte],
             name: :document_chunks_unique_interval
           )

    create constraint(:document_chunks, :document_chunks_byte_range_check,
             check: "0 <= start_byte AND start_byte < end_byte"
           )
  end

  defp revision_events do
    create table(:document_revision_events, primary_key: false) do
      add :revision_id, :binary_id, primary_key: true
      add :document_id, :binary_id, null: false
      add :parent_revision_id, :binary_id
      add :creator_id, references(:actors, type: :binary_id, on_delete: :restrict), null: false
      add :source, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    execute """
    ALTER TABLE document_revision_events
      ADD CONSTRAINT document_revision_events_revision_scope_fkey
        FOREIGN KEY (document_id, revision_id) REFERENCES document_revisions (document_id, id)
        ON DELETE CASCADE,
      ADD CONSTRAINT document_revision_events_parent_scope_fkey
        FOREIGN KEY (document_id, parent_revision_id) REFERENCES document_revisions (document_id, id)
    """

    create constraint(:document_revision_events, :document_revision_events_source_check,
             check: """
             (source = 'create' AND parent_revision_id IS NULL) OR
             (source IN ('direct','manual') AND parent_revision_id IS NOT NULL)
             """
           )
  end

  def down do
    # Rollback is deliberately only possible before a D2 write. Never coerce
    # a D2 revision to a legacy title or discard live auxiliary state.
    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM documents WHERE content_format <> 'legacy' OR scope_binding_id IS NOT NULL)
          OR EXISTS (SELECT 1 FROM document_categories)
          OR EXISTS (SELECT 1 FROM document_revision_events) THEN
        RAISE EXCEPTION 'D2 data exists; preserve it and repair forward';
      END IF;
    END $$
    """

    drop table(:document_revision_events)
    drop table(:document_chunks)
    drop table(:document_chunk_indexes)

    execute """
    ALTER TABLE document_change_snapshots
      DROP CONSTRAINT document_change_snapshots_base_scope_fkey,
      DROP CONSTRAINT document_change_snapshots_publication_scope_fkey,
      DROP CONSTRAINT document_change_snapshots_source_check,
      DROP COLUMN source_copy_id, DROP COLUMN source_copy_version
    """

    execute "ALTER TABLE document_working_copies DROP CONSTRAINT document_working_copies_base_scope_fkey"
    drop constraint(:document_working_copies, :document_working_copies_version_positive)
    drop constraint(:document_blocks, :document_blocks_role_position_check)
    drop index(:document_blocks, [:revision_id], name: :document_blocks_one_title)
    drop index(:document_blocks, [:revision_id, :id])

    alter table(:document_blocks) do
      remove :role
    end

    execute "ALTER TABLE document_revisions ALTER COLUMN title SET NOT NULL"
    execute "ALTER TABLE document_revisions DROP CONSTRAINT document_revisions_parent_scope_fkey"
    drop constraint(:document_revisions, :document_revisions_content_source_check)
    drop index(:document_revisions, [:document_id], name: :document_revisions_one_d2_root)
    drop index(:document_revisions, [:document_id, :id])

    alter table(:document_revisions) do
      remove :creator_id
    end

    execute "DROP TRIGGER documents_native_immutable ON documents"
    execute "DROP FUNCTION documents_reject_native_change()"

    execute "ALTER TABLE documents ALTER COLUMN status SET NOT NULL, ALTER COLUMN status SET DEFAULT 'draft'"

    execute "ALTER TABLE documents ALTER COLUMN kind SET NOT NULL, ALTER COLUMN kind SET DEFAULT 'general'"

    drop constraint(:documents, :documents_content_scope_check)
    drop index(:documents, [:is_native, :id])
    drop index(:documents, [:category_id])

    alter table(:documents) do
      remove :category_id
      remove :scope_binding_id
      remove :locked
      remove :content_format
      remove :is_native
    end

    drop table(:document_categories)
  end
end
