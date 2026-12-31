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
    do:
      Map.take(document, [
        :id,
        :review_id,
        :title,
        :version,
        :inserted_at,
        :updated_at,
        :content_document_id,
        :content_labels
      ])

  def document(receipt, opts \\ [])
  def document(%{result: "committed"} = receipt, _opts), do: receipt

  def document(document, opts) do
    document
    |> document_summary()
    |> Map.merge(content_data(document))
    |> maybe_content_ref(document.document_id, document.document_revision_id, opts)
  end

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

  def revision_summary(revision, opts \\ []) do
    revision
    |> Map.take([:id, :document_id, :title, :version, :inserted_at])
    |> maybe_content_ref(
      Map.get(revision, :content_document_id),
      Map.get(revision, :document_revision_id),
      opts
    )
  end

  def revision(revision, opts \\ []) do
    revision
    |> revision_summary(opts)
    |> Map.merge(content_data(revision))
  end

  defp maybe_content_ref(view, doc_id, rev_id, opts) do
    if Keyword.get(opts, :include_content_ref, false) and is_binary(doc_id) and is_binary(rev_id) do
      Map.merge(view, %{content_document_id: doc_id, document_revision_id: rev_id})
    else
      view
    end
  end
end
