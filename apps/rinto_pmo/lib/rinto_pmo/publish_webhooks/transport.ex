defmodule RintoPMO.PublishWebhooks.Transport do
  @moduledoc false

  alias RintoPMO.PublishWebhooks.{Attempt, Delivery, Destination}

  @finch RintoPMO.PublishWebhooks.Finch

  @spec send_delivery(Delivery.t(), Attempt.t()) :: map()
  def send_delivery(delivery, attempt) do
    start = System.monotonic_time(:millisecond)

    outcome =
      post_json(attempt.destination, delivery.id, delivery.body)

    outcome
    |> result()
    |> Map.put(:duration_ms, System.monotonic_time(:millisecond) - start)
  end

  @doc "POST one JSON body to a protected, address-pinned destination without following redirects or retrying."
  def post_json(destination, delivery_id, body) do
    with {:ok, url} <- Destination.open(destination),
         {:ok, uri, ip} <- Destination.resolve(url) do
      post(uri, ip, delivery_id, body)
    end
  end

  defp post(uri, ip, delivery_id, body) do
    # Keep the approved numeric address for the socket and the original name
    # for Host and TLS validation. No second DNS lookup chooses the peer.
    pinned = %{uri | host: ip |> :inet.ntoa() |> List.to_string()}
    origin = URI.to_string(%{pinned | path: nil, query: nil})
    pool = Finch.Pool.new(origin, tag: uri.host)

    :ok =
      Finch.start_pool(@finch, pool,
        size: 2,
        protocols: [:http1],
        pool_max_idle_time: 60_000,
        conn_opts: [
          hostname: uri.host,
          transport_opts: [timeout: 3_000, inet6: tuple_size(ip) == 8]
        ]
      )

    Req.post(
      url: pinned,
      finch: [name: @finch, pool_tag: uri.host, pool_timeout: 5_000],
      body: body,
      headers: [
        {"host", authority(uri)},
        {"content-type", "application/json"},
        {"idempotency-key", delivery_id}
      ],
      redirect: false,
      retry: false,
      compressed: false,
      decode_body: false,
      receive_timeout: 5_000,
      request_timeout: 8_000,
      into: fn {:data, _bytes}, acc -> {:halt, acc} end
    )
  end

  defp authority(%URI{host: host, port: port, scheme: scheme}) do
    host = if String.contains?(host, ":"), do: "[" <> host <> "]", else: host
    if port == URI.default_port(scheme), do: host, else: host <> ":" <> Integer.to_string(port)
  end

  defp result({:ok, %Req.Response{status: code}}) when code in 200..299,
    do: %{status: :succeeded, http_status: code}

  defp result({:ok, %Req.Response{status: code}}), do: %{status: :failed, http_status: code}

  defp result({:error, %Req.TransportError{reason: reason}})
       when reason in [:timeout, :request_timeout, :pool_timeout],
       do: %{status: :failed, error: "timeout"}

  defp result({:error, reason})
       when reason in [:destination_unavailable, :destination_blocked, :dns_failed],
       do: %{status: :failed, error: Atom.to_string(reason)}

  defp result({:error, _reason}), do: %{status: :failed, error: "network_error"}
end
