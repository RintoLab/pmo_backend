defmodule RintoPMOWeb.V1.DocumentLabelController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Knowledge.Labels

  def candidates(conn, _params) do
    json(conn, %{data: Documents.list_library_label_candidates()})
  end

  def index(conn, %{"id" => value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, labels} <- Labels.list_for(:document, id) do
      json(conn, %{data: labels})
    end
  end

  def bind(conn, %{"id" => value, "label_id" => label_value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, label_id} <- uuid(label_value, :label_id),
         {:ok, label} <- Labels.bind(:document, id, {:id, label_id}) do
      json(conn, %{data: label})
    end
  end

  def unbind(conn, %{"id" => value, "label_id" => label_value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, label_id} <- uuid(label_value, :label_id),
         {:ok, _result} <- Labels.unbind(:document, id, label_id) do
      send_resp(conn, :no_content, "")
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
