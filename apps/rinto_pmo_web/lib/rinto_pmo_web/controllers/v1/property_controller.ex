defmodule RintoPMOWeb.V1.PropertyController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Properties
  alias RintoPMO.Properties.Input
  alias RintoPMOWeb.Plugs.ActorToken

  def index(conn, params) do
    with [] <- Map.keys(params) -- ["name"],
         {:ok, keys} <- Properties.list(params) do
      json(conn, %{data: keys})
    else
      _ -> {:error, :validation_error}
    end
  end

  def show(conn, %{"id" => value}) do
    with {:ok, id} <- path_id(value),
         {:ok, key} <- Properties.get(id) do
      json(conn, %{data: key})
    end
  end

  def create(conn, _params) do
    with :ok <- body_only(conn),
         {:ok, key} <- Properties.create_property(conn.body_params, audit(conn)) do
      conn |> put_status(:created) |> json(%{data: key})
    end
  end

  def update(conn, %{"id" => value}) do
    with {:ok, id} <- path_id(value),
         :ok <- body_only(conn),
         {:ok, key} <- Properties.update_property(id, conn.body_params, audit(conn)) do
      json(conn, %{data: key})
    else
      {:error, {:property_version_conflict, key}} ->
        {:error, :property_version_conflict, %{current: key}}

      error ->
        error
    end
  end

  defp path_id(value) do
    case Input.uuid(value) do
      :error -> {:error, :bad_request}
      ok -> ok
    end
  end

  defp body_only(conn) do
    if map_size(conn.query_params) == 0, do: :ok, else: {:error, :validation_error}
  end

  defp audit(conn), do: %{actor_id: ActorToken.current_actor!(conn).id, channel: "web"}
end
