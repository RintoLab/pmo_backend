defmodule RintoPMO.Repo.Migrations.CreateNotifyRelay do
  use Ecto.Migration

  def change do
    create table(:notify_bots, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :app_id, :text, null: false
      add :secret, :binary, null: false
      add :brand, :text, null: false
      add :tenant_key, :text
      add :open_id, :text
      add :binding_version, :integer, null: false, default: 0
      add :state, :text, null: false
      add :error_code, :text
      add :default, :boolean, null: false, default: false
      add :test_id, :uuid
      add :challenge_digest, :binary
      add :challenge_id, :uuid
      add :challenge_expires_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:notify_bots, [:app_id])
    create unique_index(:notify_bots, [:default], where: "\"default\"")

    create constraint(:notify_bots, :notify_bot_state,
             check:
               "state IN ('needs_binding','testing','ready','blocked') AND (state = 'needs_binding' OR open_id IS NOT NULL)"
           )

    create table(:notify_registrations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :bot_id, references(:notify_bots, type: :uuid)
      add :state, :text, null: false
      add :brand, :text, null: false
      add :device_code, :binary
      add :verification_url, :text
      add :expires_at, :utc_datetime_usec, null: false
      add :poll_after, :utc_datetime_usec, null: false
      add :interval, :integer, null: false
      add :poll_token, :uuid
      add :error_code, :text
      timestamps(type: :utc_datetime_usec)
    end

    create index(:notify_registrations, [:poll_after], where: "state = 'pending'")

    create table(:notify_deliveries, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :bot_id, references(:notify_bots, type: :uuid), null: false
      add :binding_version, :integer, null: false
      add :kind, :text, null: false
      add :source, :text
      add :event_id, :text
      add :payload, :map
      add :digest, :binary
      add :priority, :integer, null: false
      add :status, :text, null: false
      add :attempts, :integer, null: false, default: 0
      add :first_attempt_at, :utc_datetime_usec
      add :next_attempt_at, :utc_datetime_usec
      add :sent_at, :utc_datetime_usec
      add :lease_id, :uuid
      add :lease_until, :utc_datetime_usec
      add :in_flight, :boolean, null: false, default: false
      add :ambiguous, :boolean, null: false, default: false
      add :message_id, :text
      add :error_code, :text
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:notify_deliveries, [:source, :event_id])
    create index(:notify_deliveries, [:inserted_at], where: "kind = 'business'")
    create index(:notify_deliveries, [:status, :next_attempt_at, :priority])
    create index(:notify_deliveries, [:lease_until], where: "status = 'sending'")
    create index(:notify_deliveries, [:updated_at], where: "payload IS NOT NULL")

    create constraint(:notify_deliveries, :notify_delivery_status,
             check: "status IN ('queued','sending','retry_wait','sent','failed','unknown')"
           )

    create constraint(:notify_deliveries, :notify_delivery_kind,
             check:
               "(kind = 'business' AND source IS NOT NULL AND event_id IS NOT NULL AND digest IS NOT NULL) OR (kind = 'test' AND source IS NULL AND event_id IS NULL)"
           )
  end
end
