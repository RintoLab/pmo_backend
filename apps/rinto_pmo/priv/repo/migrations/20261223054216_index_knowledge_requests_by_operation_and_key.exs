defmodule RintoPMO.Repo.Migrations.IndexKnowledgeRequestsByOperationAndKey do
  use Ecto.Migration

  def change do
    create index(:knowledge_requests, [:operation, :request_id])
  end
end
