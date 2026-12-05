defmodule RintoPMOWeb.V1.AttachmentController do
  @moduledoc """
  Reads or deletes bound attachments. Chat uploads start at the authenticated
  chat credential endpoint instead of uploading bytes through this controller.

  `GET /attachments/:id/content` serves browser previews, including historical
  images referenced by bare UUIDs.
  """

  use RintoPMOWeb, :controller

  alias RintoPMO.Attachments
  alias RintoPMO.Utils

  def show(conn, %{"id" => id}) do
    render(conn, :show, attachment: attachments().get_attachment!(id))
  end

  def content(conn, %{"id" => id}) do
    attachment = attachments().get_attachment!(id)

    with {:ok, bytes} <- attachments().read_attachment(attachment) do
      conn
      |> put_resp_content_type(Attachments.served_content_type(attachment))
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("content-disposition", disposition(attachment))
      |> send_resp(:ok, bytes)
    end
  end

  def delete(conn, %{"id" => id}) do
    attachment = attachments().get_attachment!(id)

    with {:ok, _attachment} <- attachments().delete_attachment(attachment) do
      send_resp(conn, :no_content, "")
    end
  end

  # `inline` so a browser renders it in an <img> instead of downloading it, with
  # the original name kept for a deliberate save.
  defp disposition(attachment) do
    if Attachments.validated_image?(attachment) do
      case attachment.filename do
        nil -> "inline"
        filename -> ~s(inline; filename="#{String.replace(filename, ["\"", "\r", "\n"], "")}")
      end
    else
      "attachment"
    end
  end

  defp attachments, do: Utils.module(:attachments)
end
