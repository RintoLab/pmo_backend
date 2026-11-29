defmodule RintoPMOWeb.NotifyController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Notify
  alias RintoPMOWeb.NotifyResponse

  plug :relay_enabled

  def create(conn, _params) do
    case Notify.submit(conn.body_params) do
      {:ok, {delivery, duplicate}} ->
        conn
        |> put_resp_header("location", "/notify/#{delivery.id}")
        |> put_status(if(duplicate, do: 200, else: 202))
        |> json(%{id: delivery.id, status: delivery.status, duplicate: duplicate})

      {:error, {:rate_limited, seconds}} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(seconds))
        |> NotifyResponse.error(:rate_limited)

      {:error, code} ->
        NotifyResponse.error(conn, code)
    end
  end

  def show(conn, %{"id" => id}) do
    case Notify.receipt(id) do
      {:ok, delivery} -> json(conn, NotifyResponse.receipt(delivery))
      {:error, code} -> NotifyResponse.error(conn, code)
    end
  end

  defp relay_enabled(conn, opts), do: NotifyResponse.enabled(conn, opts)
end
