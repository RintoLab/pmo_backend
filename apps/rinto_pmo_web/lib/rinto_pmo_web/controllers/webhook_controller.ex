defmodule RintoPMOWeb.WebhookController do
  use RintoPMOWeb, :controller
  alias RintoPMO.EventBus
  alias RintoPMOWeb.NotifyResponse

  def create(conn, _params), do: respond(conn, EventBus.submit_declared(conn.body_params))

  def inbound(conn, %{"id" => id}) do
    event_headers = get_req_header(conn, "x-gitea-event")
    respond(conn, EventBus.submit_inbound(id, event_headers, conn.body_params))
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
