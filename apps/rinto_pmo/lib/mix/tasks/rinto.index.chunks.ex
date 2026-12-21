defmodule Mix.Tasks.Rinto.Index.Chunks do
  @shortdoc "Stages one bounded batch of ordinary D2 revisions for the current Chunk profile"

  @moduledoc """
  Stages one bounded batch without replacing versions, dropping older profiles, or invoking inference inline.

      mix rinto.index.chunks --limit 20
      mix rinto.index.chunks --limit 20 --after <next cursor from the previous call>

  Continue until no cursor is returned. Re-running a page is safe. Complete
  groups are left alone; building and failed groups are (re)queued using
  the existing embedding worker's deduplication. Search never fills an
  incomplete current group with old-profile or previous-head results.
  """

  use Mix.Task

  alias RintoPMO.Documents.ChunkIndex

  @impl Mix.Task
  def run(argv) do
    {opts, remaining} = OptionParser.parse!(argv, strict: [limit: :integer, after: :string])
    limit = Keyword.get(opts, :limit, 20)
    cursor = valid_cursor!(opts[:after])

    unless remaining == [] and limit in 1..100,
      do: Mix.raise("use --limit 1..100 and optional --after <revision UUID>")

    Mix.Task.run("app.start")

    case ChunkIndex.rebuild_batch(limit, cursor) do
      {:ok, %{count: count, next: next}} ->
        Mix.shell().info(
          "profile=#{ChunkIndex.profile()} considered=#{count} next=#{next || "none"}"
        )

      {:error, reason} ->
        Mix.raise(
          "Chunk staging failed; keep the original cursor and retry after inspection: #{inspect(reason)}"
        )
    end
  end

  defp valid_cursor!(nil), do: nil

  defp valid_cursor!(input) do
    case UUIDv7.cast(input) do
      {:ok, id} -> id
      :error -> Mix.raise("--after must be a revision UUID")
    end
  end
end
