defmodule RintoPMO.Repo.Migrations.PreserveAttachmentProvenance do
  use Ecto.Migration

  def up do
    alter table(:attachments) do
      add :provenance, :string, null: false, default: "unverified"
    end

    # Older chat snapshots are always inspected images. The metadata constraint
    # proves that old ordinary rows in the uninspected shape came from general
    # publication, not chat. Validated images without durable evidence cannot
    # be distinguished from older chat snapshots whose staging rows expired.
    execute """
    UPDATE attachments AS a SET provenance = 'chat_image'
    FROM attachment_uploads AS u
    WHERE u.id = a.id AND u.purpose = 'chat_image'
    """

    execute """
    UPDATE attachments SET provenance = 'legacy_shared'
    WHERE provenance = 'unverified' AND NOT is_dedicated
      AND width IS NULL AND height IS NULL AND checksum IS NULL
    """

    create constraint(:attachments, :attachments_provenance_check,
             check: "provenance IN ('unverified', 'legacy_shared', 'general', 'chat_image')"
           )

    execute """
    CREATE FUNCTION prevent_attachment_provenance_change() RETURNS trigger AS $$
    BEGIN
      IF NEW.provenance IS DISTINCT FROM OLD.provenance THEN
        RAISE check_violation USING CONSTRAINT = 'attachments_provenance_immutable';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER attachments_provenance_immutable BEFORE UPDATE ON attachments
      FOR EACH ROW EXECUTE FUNCTION prevent_attachment_provenance_change()
    """
  end

  def down do
    raise Ecto.MigrationError,
          "cannot discard attachment provenance; stop the affected writer and repair forward"
  end
end
