defmodule RintoPMO.Notify.DispatchWorker do
  @moduledoc false
  use Oban.Worker, queue: :notify, max_attempts: 1

  alias RintoPMO.Notify.Dispatch

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => _id}}), do: Dispatch.send_next()

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(40)
end
