defmodule RintoPMOWeb.V1.ReviewJSON do
  @moduledoc false

  def index(%{reviews: reviews}), do: %{data: Enum.map(reviews, &summary/1)}

  def show(%{review: review, documents: documents}),
    do: %{data: Map.put(summary(review), :documents, Enum.map(documents, &document_summary/1))}

  def summary(review) do
    review
    |> Map.take([
      :id,
      :project_id,
      :title,
      :description,
      :archived_at,
      :document_count,
      :inserted_at,
      :updated_at
    ])
    |> Map.put(:project, Map.take(review.project, [:id, :slug, :name, :status]))
  end

  def document_summary(document),
    do: Map.take(document, [:id, :review_id, :title, :version, :inserted_at, :updated_at])

  def document(document), do: Map.put(document_summary(document), :markdown, document.markdown)

  def revision_summary(revision),
    do: Map.take(revision, [:id, :document_id, :title, :version, :inserted_at])

  def revision(revision), do: Map.put(revision_summary(revision), :markdown, revision.markdown)
end
