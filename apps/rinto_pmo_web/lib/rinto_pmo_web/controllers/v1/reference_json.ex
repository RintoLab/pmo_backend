defmodule RintoPMOWeb.V1.ReferenceJSON do
  @moduledoc """
  What a `rinto://` reference points at, as much as a client needs to render it.

  One entry per URI asked about, in the order asked, repeats included -- a
  client lines these up against the occurrences in a body, and a collapsed list
  would misalign them.

  Successful supported references include a stable web URL, not a current page path.
  """

  alias RintoPMO.References
  alias RintoPMO.References.Web

  def resolve(%{references: references}), do: %{data: Enum.map(references, &data/1)}

  @doc """
  One resolved reference.
  """
  def data(reference) do
    result = %{
      uri: reference.uri,
      type: reference.type,
      state: reference.state,
      title: reference.title,
      subtitle: reference.subtitle,
      excerpt: reference.excerpt,
      document_id: reference.document_id,
      document_title: reference.document_title,
      project_slug: Map.get(reference, :project_slug),
      archived: reference.archived
    }

    with %{state: :ok} <- reference,
         {:ok, address} <- References.parse(reference.uri) do
      Map.merge(result, Map.take(Web.addresses(address), [:id, :web_url]))
    else
      _ -> result
    end
  end
end
