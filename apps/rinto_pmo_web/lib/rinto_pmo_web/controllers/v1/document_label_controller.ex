defmodule RintoPMOWeb.V1.DocumentLabelController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Knowledge.Labels
  alias RintoPMOWeb.Plugs.ActorToken

  def candidates(conn, _params) do
    json(conn, %{data: Documents.list_library_label_candidates()})
  end

  def index(conn, %{"id" => value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, %{labels: labels, writable: writable}} <-
           Labels.read_document(ActorToken.draft_book_caller(conn), id) do
      json(conn, %{data: labels, writable: writable})
    end
  end

  def bind(conn, %{"id" => value, "label_id" => label_value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, label_id} <- uuid(label_value, :label_id),
         {:ok, label} <-
           Labels.bind_document(
             ActorToken.draft_book_caller(conn),
             id,
             label_id,
             error_mode: :rest
           ) do
      json(conn, %{data: label})
    end
  end

  def unbind(conn, %{"id" => value, "label_id" => label_value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, label_id} <- uuid(label_value, :label_id),
         {:ok, result} <-
           Labels.unbind_document(
             ActorToken.draft_book_caller(conn),
             id,
             label_id,
             error_mode: :rest
           ) do
      case result do
        %{result: "committed"} = receipt -> json(conn, %{data: receipt})
        _ -> send_resp(conn, :no_content, "")
      end
    end
  end

  defp uuid(value, field) do
    with true <- byte_size(value) == 36,
         {:ok, id} <- Ecto.UUID.cast(value) do
      {:ok, id}
    else
      _ -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
