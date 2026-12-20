defmodule RintoPMO.Documents.ChunkIndexWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :embeddings,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:revision_id, :index_profile], states: :incomplete]

  alias RintoPMO.Documents.ChunkIndex
  alias RintoPMO.Utils

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"revision_id" => revision_id, "index_profile" => profile}}) do
    ai = Utils.module(:ai)

    case ChunkIndex.fill(revision_id, profile, &ai.embed_documents/1) do
      :ok ->
        :ok

      {:error, _} = error ->
        :ok = ChunkIndex.record_failure(revision_id, profile)
        error
    end
  end
end
