defmodule RintoPMOWeb.V1.PendingResolutionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents.PendingResolutions
  alias RintoPMOWeb.Plugs.ActorToken

  plug :put_no_store

  def resolve(conn, _params) do
    %{"document_id" => id, "pending_id" => pending} = conn.path_params
    attrs = conn.body_params
    actor = ActorToken.current_actor!(conn)

    if map_size(conn.query_params) == 0 and
         not Enum.any?(~w(document_id pending_id), &Map.has_key?(attrs, &1)) do
      resolve_action(conn, actor, id, pending, attrs)
    else
      {:error, :validation_error,
       %{resolution: ["identifiers belong in the path and resolution fields in the body"]}}
    end
  end

  def index(conn, %{"document_id" => id}) do
    with {:ok, page} <-
           PendingResolutions.list(ActorToken.current_actor!(conn), id, conn.query_params),
         do: json(conn, page)
  end

  defp resolve_action(conn, actor, id, pending, %{"action" => "preview"} = attrs) do
    with {:ok, preview} <- PendingResolutions.preview(actor, id, pending, attrs),
         do: json(conn, %{data: preview})
  end

  defp resolve_action(conn, actor, id, pending, %{"action" => "confirm"} = attrs) do
    with {:ok, result} <- PendingResolutions.confirm(actor, id, pending, attrs) do
      status = if result.resolution.outcome == :merged_published, do: :created, else: :ok
      conn |> put_status(status) |> json(%{data: result})
    end
  end

  defp resolve_action(_, _, _, _, _),
    do: {:error, :validation_error, %{action: ["must be preview or confirm"]}}

  defp put_no_store(conn, _options), do: put_resp_header(conn, "cache-control", "no-store")
end
