defmodule RintoPMO.Knowledge.FactEmbedding do
  @moduledoc false
  use Oban.Worker,
    queue: :embeddings,
    max_attempts: 10,
    unique: [period: :infinity, fields: [:worker, :args], states: :incomplete]

  alias RintoPMO.Knowledge.FactIndex

  def enqueue(revision_id) do
    %{revision_id: revision_id} |> new() |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"revision_id" => id}}), do: FactIndex.fill_revision(id)
end
