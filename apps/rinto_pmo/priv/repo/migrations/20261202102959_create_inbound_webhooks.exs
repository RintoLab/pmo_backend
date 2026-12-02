defmodule RintoPMO.Repo.Migrations.CreateInboundWebhooks do
  use Ecto.Migration

  def change do
    create table(:bus_inbound_webhooks, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :source, :text, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end
  end
end
