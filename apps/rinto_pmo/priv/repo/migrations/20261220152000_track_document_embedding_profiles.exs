defmodule RintoPMO.Repo.Migrations.TrackDocumentEmbeddingProfiles do
  use Ecto.Migration

  def change do
    # An existing vector has no proven model identity. Keep it, but do not
    # label it as current; the worker will regenerate it when eligible.
    alter table(:document_blocks) do
      add :embedding_profile, :text
    end

    alter table(:annotations) do
      add :embedding_profile, :text
    end

    alter table(:annotation_replies) do
      add :embedding_profile, :text
    end
  end
end
