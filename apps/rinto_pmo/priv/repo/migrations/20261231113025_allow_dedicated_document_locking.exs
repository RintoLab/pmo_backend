defmodule RintoPMO.Repo.Migrations.AllowDedicatedDocumentLocking do
  use Ecto.Migration

  def up do
    execute "ALTER TABLE documents DROP CONSTRAINT documents_content_scope_check"

    # Protect the deploy window where an older backend instance still inserts
    # dedicated documents with locked=NULL after migration runs and before swap.
    # Scoped strictly to INSERT so UPDATE cannot silently coerce NULL.
    execute """
    CREATE FUNCTION documents_default_dedicated_locked() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NOT NEW.is_native AND NEW.locked IS NULL THEN
        NEW.locked := false;
      END IF;
      RETURN NEW;
    END;
    $$
    """

    execute """
    CREATE TRIGGER documents_dedicated_locked_default
      BEFORE INSERT ON documents
      FOR EACH ROW EXECUTE FUNCTION documents_default_dedicated_locked()
    """

    execute "UPDATE documents SET locked = false WHERE NOT is_native AND locked IS NULL"

    execute """
    ALTER TABLE documents
      ADD CONSTRAINT documents_content_scope_check CHECK (
        CASE WHEN NOT is_native THEN
          content_format = 'blocks_v2' AND requirement_id IS NULL AND category_id IS NULL
          AND locked IS NOT NULL AND status IS NULL AND kind IS NULL AND NOT pin
          AND scope_binding_id IS NULL
        WHEN content_format = 'blocks_v2' AND requirement_id IS NOT NULL THEN
          scope_binding_id IS NOT NULL AND category_id IS NULL AND locked IS NULL
          AND status IS NOT NULL AND kind IS NOT NULL
        WHEN content_format = 'blocks_v2' THEN
          scope_binding_id IS NOT NULL AND locked IS NOT NULL AND status IS NULL AND kind IS NULL
        ELSE false END
      )
    """
  end

  def down do
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM documents WHERE NOT is_native AND locked = true)
         OR EXISTS (
           SELECT 1 FROM document_working_copies wc
           JOIN documents d ON d.id = wc.document_id
           WHERE NOT d.is_native
         )
         OR EXISTS (
           SELECT 1 FROM document_change_snapshots cs
           JOIN documents d ON d.id = cs.document_id
           WHERE NOT d.is_native
         )
         OR EXISTS (
           SELECT 1 FROM document_pending_resolutions pr
           JOIN documents d ON d.id = pr.document_id
           WHERE NOT d.is_native
         ) THEN
        RAISE EXCEPTION 'dedicated locking or working-copy state exists; preserve data and repair forward';
      END IF;
    END;
    $$;
    """

    execute "DROP TRIGGER documents_dedicated_locked_default ON documents"
    execute "DROP FUNCTION documents_default_dedicated_locked()"
    execute "ALTER TABLE documents DROP CONSTRAINT documents_content_scope_check"
    execute "UPDATE documents SET locked = NULL WHERE NOT is_native"

    execute """
    ALTER TABLE documents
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
  end
end
