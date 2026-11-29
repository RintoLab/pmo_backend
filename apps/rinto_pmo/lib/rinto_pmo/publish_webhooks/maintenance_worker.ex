defmodule RintoPMO.PublishWebhooks.MaintenanceWorker do
  @moduledoc false

  use Oban.Worker

  alias RintoPMO.PublishWebhooks

  @impl Oban.Worker
  def perform(_job) do
    with :ok <- PublishWebhooks.mark_interrupted_attempts() do
      PublishWebhooks.prune()
      :ok
    end
  end
end
