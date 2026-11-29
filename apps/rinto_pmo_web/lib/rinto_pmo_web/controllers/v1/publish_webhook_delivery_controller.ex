defmodule RintoPMOWeb.V1.PublishWebhookDeliveryController do
  use RintoPMOWeb, :controller

  alias RintoPMO.PublishWebhooks
  alias RintoPMO.PublishWebhooks.Delivery

  @query_fields %{
    page: {:integer, 1..1_000_000, 1},
    per_page: {:integer, 1..100, 25},
    rule_id: :uuid,
    status: :status,
    test: :boolean
  }

  def index(conn, params) do
    with {:ok, filter} <- filters(params) do
      {deliveries, has_more} = PublishWebhooks.list_deliveries(filter)

      render(conn, :index,
        deliveries: deliveries,
        page: filter.page,
        per_page: filter.per_page,
        has_more: has_more
      )
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, delivery} <- PublishWebhooks.get_delivery(id) do
      render(conn, :show, delivery: delivery)
    end
  end

  def retry(conn, %{"id" => id}) do
    with {:ok, delivery} <- PublishWebhooks.retry_delivery(id) do
      conn |> put_status(:accepted) |> render(:accepted, delivery: delivery)
    end
  end

  defp filters(params) do
    Enum.reduce_while(@query_fields, {:ok, %{}}, fn {field, type}, {:ok, acc} ->
      case cast_param(type, Map.get(params, Atom.to_string(field))) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
        :error -> {:halt, {:error, :validation_error, %{field => ["is invalid"]}}}
      end
    end)
  end

  defp cast_param({:integer, _range, default}, nil), do: {:ok, default}
  defp cast_param(_type, nil), do: {:ok, nil}
  defp cast_param(:uuid, value), do: Ecto.UUID.cast(value)
  defp cast_param(:boolean, "true"), do: {:ok, true}
  defp cast_param(:boolean, "false"), do: {:ok, false}

  defp cast_param(:status, value) do
    case Enum.find(Delivery.statuses(), &(Atom.to_string(&1) == value)) do
      nil -> :error
      status -> {:ok, status}
    end
  end

  defp cast_param({:integer, range, _default}, value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> if number in range, do: {:ok, number}, else: :error
      _ -> :error
    end
  end

  defp cast_param(_type, _value), do: :error
end
