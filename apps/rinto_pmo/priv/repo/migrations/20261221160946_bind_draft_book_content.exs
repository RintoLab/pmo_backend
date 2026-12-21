defmodule RintoPMO.Repo.Migrations.BindDraftBookContent do
  use Ecto.Migration

  def up do
    execute """
    ALTER TABLE review_documents
      ADD COLUMN content_source text NOT NULL DEFAULT 'legacy',
      ADD COLUMN document_id uuid,
      ADD COLUMN content_is_native boolean GENERATED ALWAYS AS (false) STORED,
      ALTER COLUMN title DROP NOT NULL,
      ALTER COLUMN markdown DROP NOT NULL,
      ALTER COLUMN markdown DROP DEFAULT,
      ADD CONSTRAINT review_documents_content_source_check CHECK (
        (content_source = 'legacy' AND document_id IS NULL AND title IS NOT NULL AND markdown IS NOT NULL)
        OR (content_source = 'dedicated' AND document_id IS NOT NULL AND title IS NULL AND markdown IS NULL)
      ),
      ADD CONSTRAINT review_documents_dedicated_fk FOREIGN KEY (content_is_native, document_id)
        REFERENCES documents (is_native, id) ON DELETE RESTRICT,
      ADD CONSTRAINT review_documents_document_id_key UNIQUE (document_id),
      ADD CONSTRAINT review_documents_content_owner_key UNIQUE (id, document_id)
    """

    # Existing rows have a provable legacy source. An old binary cannot insert a
    # new row: it knows neither the mandatory source nor the dedicated binding.
    execute "ALTER TABLE review_documents ALTER COLUMN content_source DROP DEFAULT"

    execute """
    CREATE FUNCTION require_dedicated_draft_book_insert() RETURNS trigger AS $$
    BEGIN
      IF NEW.content_source IS DISTINCT FROM 'dedicated' THEN
        RAISE check_violation USING CONSTRAINT = 'review_documents_new_drafts_are_dedicated';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER review_documents_new_drafts_are_dedicated BEFORE INSERT ON review_documents
      FOR EACH ROW EXECUTE FUNCTION require_dedicated_draft_book_insert()
    """

    execute """
    ALTER TABLE review_document_revisions
      ADD COLUMN content_document_id uuid,
      ADD COLUMN document_revision_id uuid,
      ALTER COLUMN title DROP NOT NULL,
      ALTER COLUMN markdown DROP NOT NULL,
      ADD CONSTRAINT review_document_revisions_content_source_check CHECK (
        (content_document_id IS NULL AND document_revision_id IS NULL AND title IS NOT NULL AND markdown IS NOT NULL)
        OR (content_document_id IS NOT NULL AND document_revision_id IS NOT NULL AND title IS NULL AND markdown IS NULL)
      ),
      ADD CONSTRAINT review_document_revisions_content_owner_fk FOREIGN KEY (document_id, content_document_id)
        REFERENCES review_documents (id, document_id) ON DELETE RESTRICT,
      ADD CONSTRAINT review_document_revisions_content_revision_fk FOREIGN KEY (content_document_id, document_revision_id)
        REFERENCES document_revisions (document_id, id) ON DELETE RESTRICT,
      ADD CONSTRAINT review_document_revisions_content_revision_key UNIQUE (document_revision_id)
    """

    execute """
    CREATE FUNCTION prevent_review_content_rebinding() RETURNS trigger AS $$
    BEGIN
      IF ROW(NEW.review_id, NEW.content_source, NEW.document_id)
         IS DISTINCT FROM ROW(OLD.review_id, OLD.content_source, OLD.document_id) THEN
        RAISE check_violation USING CONSTRAINT = 'review_documents_content_binding_immutable';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER review_documents_content_binding_immutable BEFORE UPDATE ON review_documents
      FOR EACH ROW EXECUTE FUNCTION prevent_review_content_rebinding()
    """

    execute """
    CREATE FUNCTION verify_review_revision_content() RETURNS trigger AS $$
    DECLARE owner_source text;
    BEGIN
      IF TG_OP = 'UPDATE' THEN
        IF ROW(NEW.document_id, NEW.version, NEW.content_document_id, NEW.document_revision_id)
           IS DISTINCT FROM ROW(OLD.document_id, OLD.version, OLD.content_document_id, OLD.document_revision_id) THEN
          RAISE check_violation USING CONSTRAINT = 'review_document_revisions_mapping_immutable';
        END IF;
      END IF;
      SELECT content_source INTO owner_source FROM review_documents WHERE id = NEW.document_id;
      IF owner_source IS DISTINCT FROM (CASE WHEN NEW.content_document_id IS NULL THEN 'legacy' ELSE 'dedicated' END) THEN
        RAISE check_violation USING CONSTRAINT = 'review_document_revisions_source_matches_owner';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER review_document_revisions_verify_content BEFORE INSERT OR UPDATE ON review_document_revisions
      FOR EACH ROW EXECUTE FUNCTION verify_review_revision_content()
    """

    execute """
    ALTER TABLE annotations ADD CONSTRAINT annotations_exact_location_key UNIQUE(document_id, revision_id, id)
    """

    execute """
    ALTER TABLE annotation_replies ADD CONSTRAINT annotation_replies_exact_location_key UNIQUE(annotation_id, id)
    """

    execute """
    CREATE TABLE dedicated_attachment_references (
      id uuid PRIMARY KEY,
      attachment_id uuid NOT NULL REFERENCES attachments(id) ON DELETE RESTRICT,
      document_id uuid NOT NULL,
      revision_id uuid NOT NULL,
      annotation_id uuid,
      reply_id uuid,
      CHECK (reply_id IS NULL OR annotation_id IS NOT NULL),
      FOREIGN KEY (document_id, revision_id)
        REFERENCES document_revisions(document_id, id) ON DELETE RESTRICT,
      FOREIGN KEY (document_id, revision_id, annotation_id)
        REFERENCES annotations(document_id, revision_id, id) ON DELETE RESTRICT,
      FOREIGN KEY (annotation_id, reply_id)
        REFERENCES annotation_replies(annotation_id, id) ON DELETE RESTRICT,
      UNIQUE NULLS NOT DISTINCT (attachment_id, document_id, revision_id, annotation_id, reply_id)
    )
    """
  end

  def down do
    execute "LOCK TABLE review_documents IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM review_documents WHERE content_source = 'dedicated') THEN
        RAISE EXCEPTION 'cannot remove the binding schema after dedicated writes';
      END IF;
    END $$
    """

    execute "DROP TABLE dedicated_attachment_references"
    execute "ALTER TABLE annotation_replies DROP CONSTRAINT annotation_replies_exact_location_key"
    execute "ALTER TABLE annotations DROP CONSTRAINT annotations_exact_location_key"
    execute "DROP TRIGGER review_document_revisions_verify_content ON review_document_revisions"
    execute "DROP FUNCTION verify_review_revision_content()"
    execute "DROP TRIGGER review_documents_content_binding_immutable ON review_documents"
    execute "DROP FUNCTION prevent_review_content_rebinding()"
    execute "DROP TRIGGER review_documents_new_drafts_are_dedicated ON review_documents"
    execute "DROP FUNCTION require_dedicated_draft_book_insert()"

    execute """
    ALTER TABLE review_document_revisions
      DROP COLUMN content_document_id, DROP COLUMN document_revision_id,
      ALTER COLUMN title SET NOT NULL, ALTER COLUMN markdown SET NOT NULL
    """

    execute """
    ALTER TABLE review_documents
      DROP COLUMN document_id, DROP COLUMN content_is_native, DROP COLUMN content_source,
      ALTER COLUMN title SET NOT NULL, ALTER COLUMN markdown SET NOT NULL,
      ALTER COLUMN markdown SET DEFAULT ''
    """
  end
end
