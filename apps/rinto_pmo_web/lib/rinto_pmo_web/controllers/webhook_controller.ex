defmodule RintoPMOWeb.WebhookController do
  use RintoPMOWeb, :controller
  alias RintoPMO.EventBus
  alias RintoPMOWeb.NotifyResponse

  def create(conn, _params), do: respond(conn, EventBus.submit_declared(conn.body_params))

  def inbound(%Plug.Conn{path_params: %{"id" => id}} = conn, _params) do
    respond(conn, EventBus.submit_inbound(id, conn.req_headers, conn.body_params))
  end

  defp respond(conn, {:ok, receipt}) do
    conn
    |> put_resp_header("location", "/api/v1/notifications/receipts/#{receipt.receipt_id}")
    |> put_status(if(receipt.duplicate, do: 200, else: 202))
    |> json(receipt)
  end

  defp respond(conn, :ignored), do: send_resp(conn, 204, "")

  defp respond(conn, {:error, code}), do: NotifyResponse.error(conn, code)
end
