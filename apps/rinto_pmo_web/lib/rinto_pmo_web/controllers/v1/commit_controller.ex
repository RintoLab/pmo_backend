defmodule RintoPMOWeb.V1.CommitController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Documents.Publication
  alias RintoPMO.References.Guard
  alias RintoPMO.Utils
  alias RintoPMOWeb.Plugs.ActorToken

  @doc """
  Commits several documents at once, in one transaction.

  The endpoint behind one review screen and one button. A discussion that
  changed a design usually changed more than one document, and half of that
  landing is the worst outcome available -- the documents then disagree, and
  nothing records which half is the new answer.

  Each entry is what `POST /documents/{id}/commit` takes -- including its own
  `proposal_ids`, named there for the same reason they are named here -- plus
  the `document_id` saying what it is against. Nothing new is stored: this writes
  one revision per document exactly as the single-document call would, and
  there is no batch record. It is a verb, not a noun.

  Any entry failing rolls the whole thing back, and the error names the
  document it happened in.

  One person commits, so `actor_id` is the token's and every entry gets the
  same one -- the single-document call's rule, applied to the batch. An entry
  naming its own author would be a caller deciding who agreed to what.
  """
  def create(conn, %{"action" => _} = params), do: publication_action(conn, params)

  def create(conn, params) do
    with :ok <- reject_resolution_attrs(params),
         {:ok, entries} <- entries(params, ActorToken.current_actor!(conn).id),
         {:ok, publications} <- Utils.module(:documents).commit_scoped_legacy_many(entries) do
      conn
      |> put_status(:created)
      |> put_view(json: RintoPMOWeb.V1.DocumentRevisionJSON)
      |> render(:published_many, publications: publications)
    end
  end

  @doc false
  def publication_action(conn, %{"action" => "preview"} = params) do
    with :ok <- reject_resolution_attrs(params),
         {:ok, preview} <- Publication.preview(ActorToken.current_actor!(conn), params),
         do: json(conn, preview)
  end

  def publication_action(conn, %{"action" => "publish"} = params) do
    with :ok <- reject_resolution_attrs(params),
         {:ok, publication} <- Publication.publish(ActorToken.current_actor!(conn), params) do
      conn |> put_status(:created) |> json(publication)
    end
  end

  def publication_action(_conn, _params),
    do: {:error, :validation_error, %{action: ["must be preview or publish"]}}

  defp reject_resolution_attrs(params) do
    entries =
      if is_list(params["commits"]), do: Enum.filter(params["commits"], &is_map/1), else: []

    Enum.reduce_while([params | entries], :ok, fn attrs, :ok ->
      case Documents.reject_resolution_command(attrs) do
        :ok -> {:cont, :ok}
        error -> {:halt, Guard.unwrap_error(error)}
      end
    end)
  end

  defp entries(%{"commits" => commits}, actor_id) when is_list(commits) and commits != [] do
    if Enum.all?(commits, &commit_shaped?/1) do
      # Loaded here rather than in the context, so that a document that is not
      # there is the same `404` it is everywhere else in this API -- and so
      # that it happens before a transaction is open.
      {:ok, Enum.map(commits, &{document(&1), attrs(&1, actor_id)})}
    else
      {:error, :bad_request, %{"commits" => ["each entry needs a document_id"]}}
    end
  end

  defp entries(_params, _actor_id) do
    {:error, :bad_request, %{"commits" => ["must be a non-empty list"]}}
  end

  defp attrs(commit, actor_id) do
    commit
    |> Map.delete("document_id")
    |> Map.put("actor_id", actor_id)
  end

  defp commit_shaped?(commit) do
    is_map(commit) and is_binary(Map.get(commit, "document_id"))
  end

  defp document(commit) do
    Utils.module(:documents).get_document!(Map.fetch!(commit, "document_id"))
  end
end
