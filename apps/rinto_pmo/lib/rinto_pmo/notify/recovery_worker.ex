defmodule RintoPMO.Notify.RecoveryWorker do
  @moduledoc false
  use Oban.Worker, max_attempts: 1

  alias RintoPMO.Notify.{Dispatch, Onboarding}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    with :ok <- Dispatch.recover(), do: Onboarding.recover()
  end
end
