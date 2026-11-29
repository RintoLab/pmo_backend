defmodule RintoPMO.PublishWebhooks.Worker do
  @moduledoc false

  use Oban.Worker, queue: :publish_webhooks

  alias RintoPMO.PublishWebhooks
  alias RintoPMO.PublishWebhooks.Transport

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(30)

  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: %{"delivery_id" => id}}) do
    case PublishWebhooks.begin_attempt(id, job_id) do
      {:ok, {delivery, attempt}} ->
        outcome = Transport.send_delivery(delivery, attempt)

        with {:ok, _} <- PublishWebhooks.finish_attempt(id, attempt.id, outcome), do: :ok

      {:ok, :inactive} ->
        :ok

      {:error, _reason} = error ->
        error
    end
  end
end
