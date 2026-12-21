defmodule RintoPMOWeb.V1.WorksetJSON do
  @moduledoc "Workset responses over the existing collection storage."

  alias RintoPMOWeb.V1.ReviewJSON

  def index(%{worksets: worksets}), do: %{data: Enum.map(worksets, &summary/1)}

  def show(%{workset: workset, documents: documents}),
    do: %{data: Map.put(summary(workset), :documents, Enum.map(documents, &document_summary/1))}

  defdelegate summary(workset), to: ReviewJSON
  defdelegate revision_summary(revision), to: ReviewJSON
  defdelegate revision(revision), to: ReviewJSON

  def document_summary(document) do
    {id, summary} = document |> ReviewJSON.document_summary() |> Map.pop(:review_id)
    Map.put(summary, :workset_id, id)
  end

  def document(%{result: "committed"} = receipt), do: receipt

  def document(document),
    do: Map.merge(document_summary(document), ReviewJSON.content_data(document))
end
