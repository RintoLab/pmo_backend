defmodule RintoPMOWeb.V1.PublishWebhookDeliveryJSON do
  @moduledoc false

  def index(page) do
    %{
      data: Enum.map(page.deliveries, &data/1),
      page: page.page,
      per_page: page.per_page,
      has_more: page.has_more
    }
  end

  def show(%{delivery: delivery}) do
    %{data: Map.put(data(delivery), :attempts, Enum.map(delivery.attempts, &attempt_data/1))}
  end

  def accepted(%{delivery: delivery}), do: %{data: %{id: delivery.id, status: :queued}}

  defp data(delivery) do
    payload = JSON.decode!(delivery.body)

    delivery
    |> Map.take([
      :id,
      :rule_id,
      :rule_name,
      :event_id,
      :test,
      :status,
      :attempt_count,
      :finished_at,
      :inserted_at
    ])
    |> Map.merge(%{
      project_id: payload["project_id"],
      document_id: payload["document_id"],
      revision_id: payload["revision_id"]
    })
  end

  defp attempt_data(attempt) do
    Map.take(attempt, [
      :number,
      :destination_host,
      :destination_changed,
      :started_at,
      :finished_at,
      :duration_ms,
      :http_status,
      :error
    ])
  end
end
