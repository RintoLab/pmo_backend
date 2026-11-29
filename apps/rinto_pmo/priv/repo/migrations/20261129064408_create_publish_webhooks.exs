defmodule RintoPMO.Repo.Migrations.CreatePublishWebhooks do
  use Ecto.Migration

  def change do
    create table(:publish_webhook_rules, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :enabled, :boolean, null: false, default: false
      add :scope, :string, null: false
      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all)
      add :destination, :binary, null: false
      add :destination_host, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:publish_webhook_rules, :publish_webhook_scope,
             check:
               "(scope = 'all' AND project_id IS NULL) OR (scope = 'project' AND project_id IS NOT NULL)"
           )

    create index(:publish_webhook_rules, [:project_id])

    create table(:publish_webhook_deliveries, primary_key: false) do
      add :id, :binary_id, primary_key: true
      # Rules can be deleted while their historical identity and name remain.
      add :rule_id, :binary_id, null: false
      add :rule_name, :string, null: false
      add :event_id, :binary_id, null: false
      add :test, :boolean, null: false
      add :body, :text, null: false
      add :status, :string, null: false, default: "queued"
      add :attempt_count, :integer, null: false, default: 1
      add :finished_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:publish_webhook_deliveries, [:event_id, :rule_id], where: "NOT test")
    create index(:publish_webhook_deliveries, [:inserted_at, :id])
    create index(:publish_webhook_deliveries, [:rule_id, :inserted_at, :id])
    create index(:publish_webhook_deliveries, [:status, :inserted_at, :id])

    create index(:publish_webhook_deliveries, [:finished_at],
             where: "status IN ('succeeded', 'failed')"
           )

    create index(:publish_webhook_deliveries, [:id],
             name: :publish_webhook_deliveries_pending_index,
             where: "status IN ('queued', 'sending')"
           )

    create table(:publish_webhook_attempts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :delivery_id,
          references(:publish_webhook_deliveries, type: :binary_id, on_delete: :delete_all),
          null: false

      add :number, :integer, null: false
      add :job_id, :bigint, null: false
      add :destination, :binary, null: false
      add :destination_host, :string, null: false
      add :destination_changed, :boolean, null: false, default: false
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      add :duration_ms, :integer
      add :http_status, :integer
      add :error, :string
    end

    create unique_index(:publish_webhook_attempts, [:delivery_id, :number])
    create index(:publish_webhook_attempts, [:job_id])
  end
end
