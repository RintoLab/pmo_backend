defmodule RintoPMO.Repo.Migrations.AddDedicatedAttachmentScope do
  use Ecto.Migration

  def up do
    alter table(:attachments) do
      add :is_dedicated, :boolean, default: false, null: false
    end

    execute """
    CREATE FUNCTION check_attachment_scope_immutable() RETURNS trigger AS $$
    BEGIN
      IF NEW.is_dedicated IS DISTINCT FROM OLD.is_dedicated THEN
        RAISE check_violation USING CONSTRAINT = 'attachments_scope_immutable',
          MESSAGE = 'attachment scope is fixed at insertion';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER attachments_scope_immutable
    BEFORE UPDATE ON attachments
    FOR EACH ROW EXECUTE FUNCTION check_attachment_scope_immutable()
    """
  end

  def down do
    execute "LOCK TABLE attachments IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM attachments WHERE is_dedicated) THEN
        RAISE EXCEPTION 'cannot remove the scope guard while dedicated attachments exist';
      END IF;
    END $$
    """

    execute "DROP TRIGGER attachments_scope_immutable ON attachments"
    execute "DROP FUNCTION check_attachment_scope_immutable()"

    alter table(:attachments) do
      remove :is_dedicated
    end
  end
end
