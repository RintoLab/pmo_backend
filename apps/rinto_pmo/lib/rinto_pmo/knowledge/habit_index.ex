defmodule RintoPMO.Knowledge.HabitIndex do
  @moduledoc false

  use RintoPMO, :context

  alias RintoPMO.Knowledge.{Habit, SemanticRead}
  alias RintoPMO.Utils

  @batch_size 5
  @retry_seconds 30

  def fill do
    rows =
      Repo.all(
        from h in Habit,
          where: is_nil(h.embedding) and not is_nil(h.confirmed_at) and is_nil(h.archived_at),
          where: is_nil(h.embedding_retry_at) or h.embedding_retry_at <= ^DateTime.utc_now(),
          order_by: [asc_nulls_first: h.embedding_retry_at, asc: h.id],
          limit: @batch_size,
          select: map(h, [:id, :body, :content_seq, :embedding_retry_at])
      )

    case rows do
      [] -> :empty
      rows -> embed(rows)
    end
  end

  defp embed(rows) do
    with {:ok, raw} when is_list(raw) <-
           Utils.module(:ai).embed_documents(Enum.map(rows, & &1.body)),
         true <- length(rows) == length(raw) do
      results = Enum.map(raw, &SemanticRead.vector/1)

      for {row, result} <- Enum.zip(rows, results), do: store(row, result)

      cond do
        Enum.any?(results, &match?({:error, _}, &1)) -> {:failed, :habit_embedding_unavailable}
        length(rows) == @batch_size -> :full
        true -> :done
      end
    else
      _ ->
        Enum.each(rows, &store(&1, {:error, :habit_embedding_unavailable}))
        {:failed, :habit_embedding_unavailable}
    end
  end

  defp store(row, result) do
    fields =
      case result do
        {:ok, embedding} -> [embedding: embedding, embedding_retry_at: nil]
        {:error, _} -> [embedding_retry_at: DateTime.add(DateTime.utc_now(), @retry_seconds)]
      end

    from(h in Habit,
      where: h.id == ^row.id and h.content_seq == ^row.content_seq and is_nil(h.embedding),
      where: not is_nil(h.confirmed_at) and is_nil(h.archived_at),
      where:
        fragment(
          "? IS NOT DISTINCT FROM ?",
          h.embedding_retry_at,
          type(^row.embedding_retry_at, :utc_datetime_usec)
        )
    )
    |> Repo.update_all(set: fields)
  end
end
