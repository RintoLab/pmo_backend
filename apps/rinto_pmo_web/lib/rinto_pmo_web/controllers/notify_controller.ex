defmodule RintoPMOWeb.NotifyController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Notify
  alias RintoPMOWeb.NotifyResponse

  plug :relay_enabled

  def show(conn, %{"id" => id}) do
    case Notify.receipt(id) do
      {:ok, delivery} -> json(conn, NotifyResponse.receipt(delivery))
      {:error, code} -> NotifyResponse.error(conn, code)
    end
  end

  defp relay_enabled(conn, opts), do: NotifyResponse.enabled(conn, opts)
end
