defmodule RintoPMO.Notify.PruneWorker do
  @moduledoc false
  use Oban.Worker, max_attempts: 1

  alias RintoPMO.Notify.Dispatch

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: Dispatch.prune()
end
