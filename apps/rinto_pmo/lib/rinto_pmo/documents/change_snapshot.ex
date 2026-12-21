defmodule RintoPMO.Documents.ChangeSnapshot do
  @moduledoc "An immutable, individually referenced change. Publication can attach its resulting revision."
  use RintoPMO, :schema

  schema "document_change_snapshots" do
    belongs_to :document, RintoPMO.Documents.Document
    belongs_to :base_revision, RintoPMO.Documents.DocumentRevision
    belongs_to :actor, RintoPMO.Actors.Actor
    belongs_to :published_revision, RintoPMO.Documents.DocumentRevision
    field :change, :map
    field :computed_at, :utc_datetime_usec
    field :source_copy_id, UUIDv7
    field :source_copy_version, :integer
    timestamps(updated_at: false)
  end

  def view(snapshot) do
    Map.merge(snapshot.change, %{
      "id" => snapshot.id,
      "document_id" => snapshot.document_id,
      "base_revision_id" => snapshot.base_revision_id,
      "actor_id" => snapshot.actor_id,
      "computed_at" => snapshot.computed_at,
      "captured_at" => snapshot.inserted_at,
      "published_revision_id" => snapshot.published_revision_id
    })
  end
end
