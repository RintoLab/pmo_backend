defmodule RintoPMOWeb.V1.CommitController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Documents.Publication
  alias RintoPMO.References.Guard
  alias RintoPMOWeb.Plugs.ActorToken

  def create(conn, %{"action" => _} = params), do: publication_action(conn, params)

  def create(_conn, params) do
    with :ok <- reject_resolution_attrs(params) do
      {:error, :validation_error, %{action: ["use publication preview and confirmation"]}}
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
end
