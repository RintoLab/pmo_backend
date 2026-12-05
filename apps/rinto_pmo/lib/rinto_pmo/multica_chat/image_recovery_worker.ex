defmodule RintoPMO.MulticaChat.ImageRecoveryWorker do
  @moduledoc false

  use Oban.Worker, queue: :default

  alias RintoPMO.MulticaChat.ImageSend

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}}), do: ImageSend.reconcile(id)
end
