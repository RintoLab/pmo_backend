defmodule RintoPMOWeb.V1.DocumentContentController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Utils
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.V1.DocumentContentJSON

  def show(conn, %{"document_id" => id} = params) do
    attrs = Map.take(params, ~w(revision_id working_copy actor_id))

    attrs =
      if attrs["working_copy"] in ["true", "false"],
        do: %{attrs | "working_copy" => attrs["working_copy"] == "true"},
        else: attrs

    with {:ok, content} <-
           documents().read_content(document(id), ActorToken.current_actor!(conn), attrs) do
      data = DocumentContentJSON.content(content, params["with_block_ids"] == "true")

      case content do
        %{action_permissions: permissions} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> json(%{data: Map.put(data, :action_permissions, permissions)})

        _ ->
          json(conn, %{data: data})
      end
    end
  end

  def update(conn, %{"document_id" => id} = params) do
    attrs = Map.delete(params, "document_id")

    with {:ok, updated} <-
           documents().update_scoped_content(document(id), ActorToken.current_actor!(conn), attrs) do
      status = if updated.outcome == :published, do: :created, else: :ok
      conn |> put_status(status) |> json(%{data: DocumentContentJSON.updated(updated)})
    end
  end

  defp document(id), do: documents().get_document!(id)
  defp documents, do: Utils.module(:documents)
end
