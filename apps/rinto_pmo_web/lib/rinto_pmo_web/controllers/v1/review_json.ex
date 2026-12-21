defmodule RintoPMOWeb.V1.ReviewJSON do
  @moduledoc false

  def index(%{reviews: reviews}), do: %{data: Enum.map(reviews, &summary/1)}

  def show(%{review: review, documents: documents}),
    do: %{data: Map.put(summary(review), :documents, Enum.map(documents, &document_summary/1))}

  def summary(review) do
    Map.take(review, [
      :id,
      :title,
      :description,
      :status,
      :meta,
      :archived_at,
      :document_count,
      :inserted_at,
      :updated_at
    ])
  end

  def document_summary(document),
    do: Map.take(document, [:id, :review_id, :title, :version, :inserted_at, :updated_at])

  def document(%{result: "committed"} = receipt), do: receipt

  def document(document), do: Map.merge(document_summary(document), content_data(document))

  def content_data(record) do
    view = Map.take(record, [:markdown, :content_source, :revision_id, :creator_id, :result])
    view = Enum.reject(view, fn {_key, value} -> is_nil(value) end) |> Map.new()

    if is_list(record.blocks) do
      Map.put(
        view,
        :blocks,
        Enum.map(record.blocks, &Map.take(&1, [:role, :position, :block_id, :content]))
      )
    else
      view
    end
  end

  def revision_summary(revision),
    do: Map.take(revision, [:id, :document_id, :title, :version, :inserted_at])

  def revision(revision), do: Map.merge(revision_summary(revision), content_data(revision))
end
