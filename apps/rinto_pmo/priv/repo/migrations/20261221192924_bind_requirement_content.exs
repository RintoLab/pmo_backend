defmodule RintoPMO.Repo.Migrations.BindRequirementContent do
  use Ecto.Migration

  def up do
    execute """
    ALTER TABLE requirements
      ADD COLUMN content_source text NOT NULL DEFAULT 'legacy',
      ADD COLUMN document_id uuid,
      ADD COLUMN content_is_native boolean GENERATED ALWAYS AS (false) STORED,
      ALTER COLUMN title DROP NOT NULL,
      ALTER COLUMN description DROP NOT NULL,
      ALTER COLUMN description DROP DEFAULT,
      ADD CONSTRAINT requirements_content_source_check CHECK (
        (content_source = 'legacy' AND document_id IS NULL AND title IS NOT NULL AND description IS NOT NULL)
        OR (content_source = 'dedicated' AND document_id IS NOT NULL AND title IS NULL AND description IS NULL)
      ),
      ADD CONSTRAINT requirements_dedicated_document_fk FOREIGN KEY (content_is_native, document_id)
        REFERENCES documents (is_native, id) ON DELETE RESTRICT,
      ADD CONSTRAINT requirements_dedicated_document_key UNIQUE (document_id)
    """

    execute "ALTER TABLE requirements ALTER COLUMN content_source DROP DEFAULT"

    execute """
    CREATE FUNCTION enforce_requirement_content_binding() RETURNS trigger AS $$
    BEGIN
      IF TG_OP = 'INSERT' THEN
        IF NEW.content_source IS DISTINCT FROM 'dedicated' THEN
          RAISE check_violation USING CONSTRAINT = 'requirements_new_content_is_dedicated';
        END IF;
      ELSIF ROW(NEW.content_source, NEW.document_id) IS DISTINCT FROM ROW(OLD.content_source, OLD.document_id) THEN
        RAISE check_violation USING CONSTRAINT = 'requirements_content_binding_immutable';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER requirements_enforce_content_binding BEFORE INSERT OR UPDATE ON requirements
      FOR EACH ROW EXECUTE FUNCTION enforce_requirement_content_binding()
    """
  end

  def down do
    execute "LOCK TABLE requirements IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM requirements WHERE content_source = 'dedicated') THEN
        RAISE EXCEPTION 'cannot remove requirement content bindings after dedicated writes';
      END IF;
    END $$
    """

    execute "DROP TRIGGER requirements_enforce_content_binding ON requirements"
    execute "DROP FUNCTION enforce_requirement_content_binding()"

    execute """
    ALTER TABLE requirements
      DROP COLUMN content_is_native,
      DROP COLUMN document_id,
      DROP COLUMN content_source,
      ALTER COLUMN title SET NOT NULL,
      ALTER COLUMN description SET NOT NULL,
      ALTER COLUMN description SET DEFAULT ''
    """
  end
end
