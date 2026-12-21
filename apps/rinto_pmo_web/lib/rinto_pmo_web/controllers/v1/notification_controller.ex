defmodule RintoPMOWeb.V1.NotificationController do
  use RintoPMOWeb, :controller
  alias RintoPMO.EventBus
  alias RintoPMO.EventBus.{History, InboundWebhooks, PersistentQueue, Routing, Targets}
  alias RintoPMOWeb.{Endpoint, NotifyResponse}
  alias RintoPMOWeb.Plugs.PullRequest

  def events(conn, _), do: json(conn, %{events: Routing.events()})

  def inbound_webhooks(conn, _) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> json(%{inbound_webhooks: Enum.map(InboundWebhooks.list(), &inbound_webhook/1)})
  end

  def create_inbound_webhook(conn, _) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case InboundWebhooks.create(conn.body_params) do
      {:ok, webhook} -> respond(conn, {:ok, inbound_webhook(webhook)}, 201)
      {:error, reason} -> NotifyResponse.error(conn, reason)
    end
  end

  def delete_inbound_webhook(conn, %{"id" => id}),
    do: respond(conn, InboundWebhooks.delete(id), 204)

  defp inbound_webhook(webhook) do
    path = ~p"/webhooks/#{webhook.id}"
    origin = Application.get_env(:rinto_pmo_web, :inbound_webhook_origin) || Endpoint.url()

    %{
      id: webhook.id,
      name: webhook.name,
      path: path,
      url: origin <> path,
      supported_events: InboundWebhooks.supported_events()
    }
  end

  def targets(conn, _), do: json(conn, %{targets: Targets.list()})
  def register(conn, _), do: respond(conn, Targets.register(conn.body_params), 201)

  def edit_target(conn, %{"id" => id}),
    do: respond(conn, Targets.update(id, conn.body_params), 200)

  def delete_target(conn, %{"id" => id}), do: respond(conn, Targets.delete(id), 204)
  def test_target(conn, %{"id" => id}), do: respond(conn, Targets.test(id), 200)

  def rules(conn, _) do
    case Routing.rules() do
      {:error, reason} -> NotifyResponse.error(conn, reason)
      rules -> json(conn, %{rules: rules})
    end
  end

  def create(conn, _), do: respond(conn, Routing.create(conn.body_params), 201)
  def update(conn, %{"id" => id}), do: respond(conn, Routing.update(id, conn.body_params), 200)
  def toggle(conn, %{"id" => id}), do: respond(conn, Routing.toggle(id, conn.body_params), 200)
  def delete_rule(conn, %{"id" => id}), do: respond(conn, Routing.delete(id), 204)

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

  def pull(conn, _) do
    case PullRequest.body(conn) do
      {:ok, parsed, params} -> respond(parsed, PersistentQueue.pull(params), 200)
      {:error, parsed, reason} -> PullRequest.error(parsed, reason)
    end
  end

  def receipt(conn, %{"id" => id}) do
    case Routing.cast_id(id) do
      {:ok, uuid} -> respond(conn, EventBus.lookup(uuid), 200)
      {:error, reason} -> NotifyResponse.error(conn, reason)
    end
  end

  defp respond(conn, {:ok, :deleted}, 204), do: send_resp(conn, 204, "")
  defp respond(conn, {:ok, value}, status), do: conn |> put_status(status) |> json(value)
  defp respond(conn, {:error, code}, _), do: NotifyResponse.error(conn, code)
end
