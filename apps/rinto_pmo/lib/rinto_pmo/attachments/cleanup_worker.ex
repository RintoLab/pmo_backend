defmodule RintoPMO.Attachments.CleanupWorker do
  @moduledoc "Reclaims expired attachment applications; never scans or reclaims bound attachments."

  use Oban.Worker, queue: :default, max_attempts: 5

  alias RintoPMO.Attachments

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: Attachments.cleanup_expired()
end
