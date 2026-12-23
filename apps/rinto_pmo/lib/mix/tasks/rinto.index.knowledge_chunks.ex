defmodule Mix.Tasks.Rinto.Index.KnowledgeChunks do
  @shortdoc "Stages current-profile chunks for confirmed dedicated Fact or Habit versions"

  @moduledoc """
  Stages one bounded page of a single knowledge type. No body, pointer,
  decision or old index profile is replaced, and inference is not run inline.

      mix rinto.index.knowledge_chunks --type fact --limit 20
      mix rinto.index.knowledge_chunks --type habit --limit 20 --after <record UUID>

  Resume with the returned cursor for the same type and profile. Repeating
  a page is safe; ready groups are unchanged, and incomplete jobs deduplicate.
  """

  use Mix.Task

  alias RintoPMO.Documents.ChunkIndex
  alias RintoPMO.Knowledge.ChunkRebuild

  @impl Mix.Task
  def run(argv) do
    {opts, remaining} =
      OptionParser.parse!(argv, strict: [type: :string, limit: :integer, after: :string])

    type = type!(opts[:type])
    limit = Keyword.get(opts, :limit, 20)
    cursor = cursor!(opts[:after])

    unless remaining == [] and limit in 1..100,
      do: Mix.raise("use --type fact|habit, --limit 1..100 and optional --after <record UUID>")

    Mix.Task.run("app.start")

    case ChunkRebuild.batch(type, limit, cursor) do
      {:ok, %{count: count, next: next}} ->
        Mix.shell().info(
          "type=#{type} profile=#{ChunkIndex.profile()} considered=#{count} next=#{next || "none"}"
        )

      {:error, reason} ->
        Mix.raise(
          "Knowledge Chunk staging failed; keep the cursor and inspect: #{inspect(reason)}"
        )
    end
  end

  defp type!("fact"), do: :fact
  defp type!("habit"), do: :habit
  defp type!(_), do: Mix.raise("--type must be fact or habit")

  defp cursor!(nil), do: nil

  defp cursor!(input) do
    case UUIDv7.cast(input) do
      {:ok, id} -> id
      :error -> Mix.raise("--after must be a record UUID")
    end
  end
end
