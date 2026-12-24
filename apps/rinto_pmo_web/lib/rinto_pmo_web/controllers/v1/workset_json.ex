defmodule RintoPMOWeb.V1.WorksetJSON do
  @moduledoc "Workset responses over the existing collection storage."

  alias RintoPMOWeb.V1.ReviewJSON

  def index(%{worksets: worksets}), do: %{data: Enum.map(worksets, &summary/1)}

  def show(%{workset: workset, documents: documents}),
    do: %{data: Map.put(summary(workset), :documents, Enum.map(documents, &document_summary/1))}

  defdelegate summary(workset), to: ReviewJSON
  def revision_summary(revision, opts \\ []), do: ReviewJSON.revision_summary(revision, opts)
  def revision(revision, opts \\ []), do: ReviewJSON.revision(revision, opts)

  def document_summary(document) do
    {id, summary} = document |> ReviewJSON.document_summary() |> Map.pop(:review_id)
    Map.put(summary, :workset_id, id)
  end

  def document(receipt, opts \\ [])
  def document(%{result: "committed"} = receipt, _opts), do: receipt

  def document(document, opts) do
    {id, view} = document |> ReviewJSON.document(opts) |> Map.pop(:review_id)
    Map.put(view, :workset_id, id)
  end
end
