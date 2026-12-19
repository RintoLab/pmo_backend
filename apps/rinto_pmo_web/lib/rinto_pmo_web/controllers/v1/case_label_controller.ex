defmodule RintoPMOWeb.V1.CaseLabelController do
  @moduledoc false
  use RintoPMOWeb, :controller

  alias RintoPMO.Cases

  def index(conn, %{"id" => value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, labels} <- Cases.list_labels(id) do
      json(conn, %{data: labels})
    end
  end

  def bind(conn, %{"id" => value, "label_id" => label_value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, label_id} <- uuid(label_value, :label_id),
         {:ok, label} <- Cases.bind_label(id, label_id) do
      json(conn, %{data: label})
    end
  end

  def unbind(conn, %{"id" => value, "label_id" => label_value}) do
    with {:ok, id} <- uuid(value, :id),
         {:ok, label_id} <- uuid(label_value, :label_id),
         {:ok, _result} <- Cases.unbind_label(id, label_id) do
      send_resp(conn, :no_content, "")
    end
  end

  defp uuid(value, field) do
    with true <- is_binary(value) and byte_size(value) == 36,
         {:ok, id} <- Ecto.UUID.cast(value) do
      {:ok, String.downcase(id)}
    else
      _ -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
