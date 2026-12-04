defmodule RintoPMOWeb.StableReferenceController do
  use RintoPMOWeb, :controller

  alias RintoPMO.References.Web

  def show(conn, _params) do
    %{"type" => type, "id" => id} = conn.path_params

    result =
      if conn.query_string == "",
        do: Web.location(type, id),
        else: {:error, :not_convertible}

    case result do
      {:ok, location} ->
        redirect(conn, to: location)

      {:error, :reference_origin_not_configured} ->
        send_resp(conn, 503, "Frontend origin not configured")

      {:error, _} ->
        send_resp(conn, 404, "Not found")
    end
  end
end
