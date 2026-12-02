defmodule RintoPMO.Repo.Migrations.MarkPlaintextFeishuCredentials do
  use Ecto.Migration

  def up do
    alter table(:notify_bots) do
      add :secret_plaintext, :boolean, null: false, default: false
    end

    alter table(:notify_registrations) do
      add :device_code_plaintext, :boolean, null: false, default: false
    end
  end

  def down do
    execute("LOCK TABLE notify_bots, notify_registrations IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT FROM notify_bots WHERE secret_plaintext AND deleted_at IS NULL)
        OR EXISTS (SELECT FROM notify_registrations WHERE device_code_plaintext AND device_code IS NOT NULL)
      THEN
        RAISE EXCEPTION 'convert Feishu credentials back to the legacy format before rollback';
      END IF;
    END
    $$
    """)

    alter table(:notify_registrations) do
      remove :device_code_plaintext
    end

    alter table(:notify_bots) do
      remove :secret_plaintext
    end
  end
end
