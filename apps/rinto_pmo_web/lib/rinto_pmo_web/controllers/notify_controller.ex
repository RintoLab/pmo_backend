defmodule RintoPMOWeb.NotifyController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Notify
  alias RintoPMOWeb.NotifyResponse

  def show(conn, %{"id" => id}) do
    case Notify.receipt(id) do
      {:ok, delivery} -> json(conn, NotifyResponse.receipt(delivery))
      {:error, code} -> NotifyResponse.error(conn, code)
    end
  end
end
