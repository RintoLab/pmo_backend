defmodule RintoPMOWeb.V1.WorksetPrototypeController do
  use RintoPMOWeb, :controller

  alias Plug.Conn.Utils
  alias RintoPMO.WorksetPrototypes
  alias RintoPMOWeb.PrototypePreview.{Grant, Settings}

  def index(conn, %{"id" => workset_id}) do
    data = workset_id |> WorksetPrototypes.list() |> Enum.map(&summary/1)
    json(conn, %{data: data})
  end

  def create(conn, %{"id" => workset_id}) do
    with :ok <- require_json(conn),
         {:ok, prototype} <- WorksetPrototypes.create(workset_id, conn.body_params) do
      conn |> put_status(:created) |> json(%{data: summary(prototype)})
    end
  end

  def append(conn, %{"id" => workset_id, "prototype_id" => id}) do
    with :ok <- require_json(conn),
         {:ok, prototype} <- WorksetPrototypes.append(workset_id, id, conn.body_params["files"]) do
      json(conn, %{data: summary(prototype)})
    end
  end

  def preview(conn, %{"id" => workset_id, "prototype_id" => id}) do
    prototype = WorksetPrototypes.get!(workset_id, id)

    with {:ok, settings} <- Settings.for_api_host(conn.host),
         {:ok, grant} <- Grant.issue(settings, prototype) do
      conn |> put_resp_header("cache-control", "no-store") |> json(%{data: grant})
    end
  end

  defp require_json(conn) do
    with [value] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Utils.media_type(value) do
      :ok
    else
      _ -> {:error, :unsupported_prototype_media_type}
    end
  end

  defp summary(prototype) do
    Map.take(prototype, [
      :id,
      :workset_id,
      :title,
      :entry_path,
      :ready,
      :file_count,
      :byte_size,
      :inserted_at,
      :updated_at
    ])
  end
end
