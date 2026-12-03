defmodule RintoPMO.Repo.Migrations.RemoveInboundSourceType do
  use Ecto.Migration

  def change do
    alter table(:bus_inbound_webhooks) do
      remove :source, :text, null: false, default: "gitea"
    end
  end
end
