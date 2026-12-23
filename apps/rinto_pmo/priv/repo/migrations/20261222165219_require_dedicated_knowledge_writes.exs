defmodule RintoPMO.Repo.Migrations.RequireDedicatedKnowledgeWrites do
  use Ecto.Migration

  def up do
    execute """
    CREATE FUNCTION require_dedicated_fact_insert() RETURNS trigger AS $$
    BEGIN
      IF NEW.content_source IS DISTINCT FROM 'dedicated' THEN
        RAISE check_violation USING CONSTRAINT = 'facts_new_content_is_dedicated';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE FUNCTION require_dedicated_fact_revision_insert() RETURNS trigger AS $$
    BEGIN
      IF NEW.content_document_id IS NULL OR NEW.document_revision_id IS NULL THEN
        RAISE check_violation USING CONSTRAINT = 'fact_revisions_new_content_is_dedicated';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER facts_require_dedicated_insert BEFORE INSERT ON facts
      FOR EACH ROW EXECUTE FUNCTION require_dedicated_fact_insert()
    """

    execute """
    CREATE TRIGGER fact_revisions_require_dedicated_insert BEFORE INSERT ON fact_revisions
      FOR EACH ROW EXECUTE FUNCTION require_dedicated_fact_revision_insert()
    """
  end

  def down, do: raise("knowledge write cutover is forward-only; do not re-enable legacy writers")
end
