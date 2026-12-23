defmodule RintoPMO.Repo.Migrations.BindKnowledgeContent do
  use Ecto.Migration

  def up do
    execute """
    ALTER TABLE facts
      ADD COLUMN content_source text NOT NULL DEFAULT 'legacy',
      ADD COLUMN document_id uuid,
      ADD COLUMN content_is_native boolean GENERATED ALWAYS AS (false) STORED,
      ADD CONSTRAINT facts_content_source_check CHECK (
        (content_source = 'legacy' AND document_id IS NULL) OR
        (content_source = 'dedicated' AND document_id IS NOT NULL)
      ),
      ADD CONSTRAINT facts_content_document_fk FOREIGN KEY (content_is_native, document_id)
        REFERENCES documents (is_native, id) ON DELETE RESTRICT,
      ADD CONSTRAINT facts_content_document_key UNIQUE (document_id),
      ADD CONSTRAINT facts_record_document_key UNIQUE (id, document_id)
    """

    execute """
    ALTER TABLE fact_revisions
      ADD COLUMN content_document_id uuid,
      ADD COLUMN document_revision_id uuid,
      ALTER COLUMN subject DROP NOT NULL,
      ALTER COLUMN statement DROP NOT NULL,
      ADD CONSTRAINT fact_revisions_content_shape CHECK (
        (content_document_id IS NULL AND document_revision_id IS NULL
          AND subject IS NOT NULL AND statement IS NOT NULL) OR
        (content_document_id IS NOT NULL AND document_revision_id IS NOT NULL
          AND subject IS NULL AND statement IS NULL AND applies_to IS NULL AND evidence IS NULL)
      ),
      ADD CONSTRAINT fact_revisions_content_owner_fk FOREIGN KEY (fact_id, content_document_id)
        REFERENCES facts (id, document_id) ON DELETE RESTRICT,
      ADD CONSTRAINT fact_revisions_content_revision_fk FOREIGN KEY (content_document_id, document_revision_id)
        REFERENCES document_revisions (document_id, id) ON DELETE RESTRICT,
      ADD CONSTRAINT fact_revisions_content_revision_key UNIQUE (document_revision_id)
    """

    execute """
    CREATE FUNCTION enforce_fact_binding() RETURNS trigger AS $$
    BEGIN
      IF ROW(NEW.type, NEW.content_source, NEW.document_id) IS DISTINCT FROM
         ROW(OLD.type, OLD.content_source, OLD.document_id) THEN
        RAISE check_violation USING CONSTRAINT = 'facts_content_binding_immutable';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER facts_enforce_content_binding BEFORE UPDATE OF type, content_source, document_id
      ON facts FOR EACH ROW EXECUTE FUNCTION enforce_fact_binding()
    """

    execute """
    CREATE FUNCTION enforce_fact_revision_binding() RETURNS trigger AS $$
    BEGIN
      IF TG_OP = 'UPDATE' AND ROW(NEW.fact_id, NEW.content_document_id, NEW.document_revision_id)
        IS DISTINCT FROM ROW(OLD.fact_id, OLD.content_document_id, OLD.document_revision_id) THEN
        RAISE check_violation USING CONSTRAINT = 'fact_revisions_content_binding_immutable';
      END IF;
      IF (SELECT content_source FROM facts WHERE id = NEW.fact_id) = 'dedicated'
        AND NEW.content_document_id IS NULL THEN
        RAISE check_violation USING CONSTRAINT = 'fact_revisions_dedicated_content_required';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER fact_revisions_enforce_content_binding
      BEFORE INSERT OR UPDATE OF fact_id, content_document_id, document_revision_id ON fact_revisions
      FOR EACH ROW EXECUTE FUNCTION enforce_fact_revision_binding()
    """
  end

  def down do
    execute "LOCK TABLE facts, fact_revisions IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM facts WHERE content_source = 'dedicated') THEN
        RAISE EXCEPTION 'cannot remove knowledge content bindings after dedicated writes';
      END IF;
    END $$
    """

    execute "DROP TRIGGER fact_revisions_enforce_content_binding ON fact_revisions"
    execute "DROP FUNCTION enforce_fact_revision_binding()"
    execute "DROP TRIGGER facts_enforce_content_binding ON facts"
    execute "DROP FUNCTION enforce_fact_binding()"

    execute """
    ALTER TABLE fact_revisions
      DROP COLUMN content_document_id,
      DROP COLUMN document_revision_id,
      ALTER COLUMN subject SET NOT NULL,
      ALTER COLUMN statement SET NOT NULL
    """

    execute "ALTER TABLE facts DROP COLUMN content_is_native, DROP COLUMN document_id, DROP COLUMN content_source"
  end
end
