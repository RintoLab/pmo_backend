defmodule RintoPMOWeb.V1.PublishWebhookRuleController do
  use RintoPMOWeb, :controller

  alias RintoPMO.PublishWebhooks

  def index(conn, _params), do: render(conn, :index, rules: PublishWebhooks.list_rules())

  def show(conn, %{"id" => id}) do
    with {:ok, rule} <- PublishWebhooks.get_rule(id), do: render(conn, :show, rule: rule)
  end

  def create(conn, _params) do
    with {:ok, rule} <- PublishWebhooks.create_rule(conn.body_params) do
      conn |> put_status(:created) |> render(:show, rule: rule)
    end
  end

  def update(conn, %{"id" => id}) do
    with {:ok, rule} <- PublishWebhooks.update_rule(id, conn.body_params) do
      render(conn, :show, rule: rule)
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, _rule} <- PublishWebhooks.delete_rule(id), do: send_resp(conn, :no_content, "")
  end

  def send_test(conn, %{"id" => id}) do
    with {:ok, delivery} <- PublishWebhooks.test_rule(id) do
      conn
      |> put_view(json: RintoPMOWeb.V1.PublishWebhookDeliveryJSON)
      |> put_status(:accepted)
      |> render(:accepted, delivery: delivery)
    end
  end
end
