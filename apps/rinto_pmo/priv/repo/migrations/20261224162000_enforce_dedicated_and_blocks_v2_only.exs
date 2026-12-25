defmodule RintoPMO.Repo.Migrations.EnforceDedicatedAndBlocksV2Only do
  use Ecto.Migration

  def up do
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM documents WHERE content_format = 'legacy')
         OR EXISTS (SELECT 1 FROM review_documents WHERE content_source = 'legacy')
         OR EXISTS (SELECT 1 FROM review_document_revisions WHERE content_document_id IS NULL OR document_revision_id IS NULL)
         OR EXISTS (SELECT 1 FROM facts WHERE content_source = 'legacy')
         OR EXISTS (SELECT 1 FROM fact_revisions WHERE content_document_id IS NULL OR document_revision_id IS NULL)
         OR EXISTS (SELECT 1 FROM requirements WHERE content_source = 'legacy') THEN
        RAISE EXCEPTION 'legacy content rows detected; run clean-and-reimport before migrating RINTO-48';
      END IF;
    END;
    $$;
    """

    execute """
    ALTER TABLE documents
      ALTER COLUMN content_format SET DEFAULT 'blocks_v2',
      DROP CONSTRAINT documents_content_scope_check,
      ADD CONSTRAINT documents_content_scope_check CHECK (
        CASE WHEN NOT is_native THEN
          content_format = 'blocks_v2' AND requirement_id IS NULL AND category_id IS NULL
          AND locked IS NULL AND status IS NULL AND kind IS NULL AND NOT pin
          AND scope_binding_id IS NULL
        WHEN content_format = 'blocks_v2' AND requirement_id IS NOT NULL THEN
          scope_binding_id IS NOT NULL AND category_id IS NULL AND locked IS NULL
          AND status IS NOT NULL AND kind IS NOT NULL
        WHEN content_format = 'blocks_v2' THEN
          scope_binding_id IS NOT NULL AND locked IS NOT NULL AND status IS NULL AND kind IS NULL
        ELSE false END
      )
    """

    execute """
    ALTER TABLE review_documents
      ALTER COLUMN content_source SET DEFAULT 'dedicated',
      DROP CONSTRAINT review_documents_content_source_check,
      ADD CONSTRAINT review_documents_content_source_check CHECK (
        content_source = 'dedicated' AND document_id IS NOT NULL AND title IS NULL AND markdown IS NULL
      )
    """

    execute """
    ALTER TABLE review_document_revisions
      DROP CONSTRAINT review_document_revisions_content_source_check,
      ADD CONSTRAINT review_document_revisions_content_source_check CHECK (
        content_document_id IS NOT NULL AND document_revision_id IS NOT NULL AND title IS NULL AND markdown IS NULL
      )
    """

    execute """
    ALTER TABLE requirements
      ALTER COLUMN content_source SET DEFAULT 'dedicated',
      DROP CONSTRAINT requirements_content_source_check,
      ADD CONSTRAINT requirements_content_source_check CHECK (
        content_source = 'dedicated' AND document_id IS NOT NULL AND title IS NULL AND description IS NULL
      )
    """

    execute """
    ALTER TABLE facts
      ALTER COLUMN content_source SET DEFAULT 'dedicated',
      DROP CONSTRAINT facts_content_source_check,
      ADD CONSTRAINT facts_content_source_check CHECK (
        content_source = 'dedicated' AND document_id IS NOT NULL
      )
    """

    execute """
    ALTER TABLE fact_revisions
      DROP CONSTRAINT fact_revisions_content_shape,
      ADD CONSTRAINT fact_revisions_content_shape CHECK (
        content_document_id IS NOT NULL
        AND document_revision_id IS NOT NULL
        AND subject IS NULL
        AND statement IS NULL
        AND applies_to IS NULL
        AND evidence IS NULL
      )
    """
  end

  def down do
    raise "legacy content removal migration is forward-only; restore pre-cutover DB backup to roll back"
  end
end
