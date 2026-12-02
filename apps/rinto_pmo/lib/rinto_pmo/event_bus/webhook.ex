defmodule RintoPMO.EventBus.Webhook do
  @moduledoc "Posts the structured event envelope once per delivery attempt."
  @behaviour RintoPMO.EventBus.Channel
  alias RintoPMO.EventBus.Target
  alias RintoPMO.PublishWebhooks.Transport
  alias RintoPMO.Repo

  @impl true
  def send_event(target_id, delivery_id, envelope) do
    target = Repo.get!(Target, target_id)

    case Transport.post_json(target.destination, delivery_id, Jason.encode!(envelope)) do
      {:ok, %{status: code}} ->
        {:observed, result(code), %{"http_status" => code}}

      {:error, :dns_failed} ->
        {:error, :temporary}

      {:error, reason} when reason in [:destination_blocked, :destination_unavailable] ->
        {:error, :rejected}

      {:error, _} ->
        {:error, :unknown}
    end
  end

  defp result(code) when code in 200..299, do: :ok
  defp result(code) when code in [408, 429] or code >= 500, do: {:error, :temporary}
  defp result(_), do: {:error, :rejected}
end
