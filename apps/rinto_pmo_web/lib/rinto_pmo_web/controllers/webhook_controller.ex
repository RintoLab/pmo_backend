defmodule RintoPMOWeb.WebhookController do
  use RintoPMOWeb, :controller
  alias RintoPMO.EventBus
  alias RintoPMOWeb.NotifyResponse

  def create(conn, _params) do
    case EventBus.submit_declared(conn.body_params) do
      {:ok, receipt} ->
        conn
        |> put_resp_header("location", "/api/v1/notifications/receipts/#{receipt.receipt_id}")
        |> put_status(if(receipt.duplicate, do: 200, else: 202))
        |> json(receipt)

      {:error, code} ->
        NotifyResponse.error(conn, code)
    end
  end
end
