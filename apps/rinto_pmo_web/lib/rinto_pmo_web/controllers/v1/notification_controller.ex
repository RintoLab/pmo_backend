defmodule RintoPMOWeb.V1.NotificationController do
  use RintoPMOWeb, :controller
  alias RintoPMO.EventBus
  alias RintoPMO.EventBus.{History, InboundWebhooks, Routing, Targets}
  alias RintoPMOWeb.NotifyResponse

  def events(conn, _), do: json(conn, %{events: Routing.events()})

  def create_inbound_webhook(conn, _) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case InboundWebhooks.create(conn.body_params) do
      {:ok, webhook} ->
        respond(
          conn,
          {:ok, %{id: webhook.id, source: webhook.source, path: "/webhooks/#{webhook.id}"}},
          201
        )

      {:error, reason} ->
        NotifyResponse.error(conn, reason)
    end
  end

  def targets(conn, _), do: json(conn, %{targets: Targets.list()})
  def register(conn, _), do: respond(conn, Targets.register(conn.body_params), 201)

  def edit_target(conn, %{"id" => id}),
    do: respond(conn, Targets.update(id, conn.body_params), 200)

  def test_target(conn, %{"id" => id}), do: respond(conn, Targets.test(id), 200)
  def rules(conn, _), do: json(conn, %{rules: Routing.rules()})
  def create(conn, _), do: respond(conn, Routing.create(conn.body_params), 201)
  def update(conn, %{"id" => id}), do: respond(conn, Routing.update(id, conn.body_params), 200)
  def toggle(conn, %{"id" => id}), do: respond(conn, Routing.toggle(id, conn.body_params), 200)

  def history(conn, %{"id" => id} = params) do
    case Integer.parse(to_string_offset(Map.get(params, "offset", "0"))) do
      {n, ""} when n in 0..2_147_483_647 -> respond(conn, History.list(id, n), 200)
      _ -> NotifyResponse.error(conn, :invalid_fields)
    end
  end

  defp to_string_offset(value) when is_binary(value), do: value
  defp to_string_offset(_), do: ""

  def retry(conn, %{"id" => id, "delivery_id" => delivery_id}),
    do: respond(conn, History.retry(id, delivery_id), 202)

  def receipt(conn, %{"id" => id}) do
    case Routing.cast_id(id) do
      {:ok, uuid} -> respond(conn, EventBus.lookup(uuid), 200)
      {:error, reason} -> NotifyResponse.error(conn, reason)
    end
  end

  defp respond(conn, {:ok, value}, status), do: conn |> put_status(status) |> json(value)
  defp respond(conn, {:error, code}, _), do: NotifyResponse.error(conn, code)
end
