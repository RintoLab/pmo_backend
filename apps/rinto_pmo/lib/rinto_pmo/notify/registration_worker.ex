defmodule RintoPMO.Notify.RegistrationWorker do
  @moduledoc false
  use Oban.Worker, max_attempts: 1

  alias RintoPMO.Notify.Onboarding

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}}), do: Onboarding.poll(id)

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(15)
end
