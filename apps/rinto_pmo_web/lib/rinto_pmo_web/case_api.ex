defmodule RintoPMOWeb.CaseAPI do
  @moduledoc false
  alias RintoPMO.Knowledge.Cases
  alias RintoPMOWeb.{Endpoint, KnowledgeAPI}

  @cursor String.duplicate("a", 512)
  @uuid "00000000-0000-7000-8000-000000000000"
  @metadata %{
    habit_id: @uuid,
    habit_revision_id: @uuid,
    base_revision_id: @uuid,
    case_current_revision_id: @uuid,
    content_seq: 9_007_199_254_740_991,
    classification: "historical_confirmed",
    archived_at: "2026-12-15T12:00:00.000000Z",
    habit_subject: String.duplicate(<<1>>, 512)
  }

  def call(op, params, actor_id, channel, sources) do
    ctx = %{
      actor_id: actor_id,
      channel: channel,
      sources: sources,
      fits_version?: &fits_version?/3,
      verify: &verify/2,
      page: &page/4
    }

    case Cases.call(op, params, ctx) do
      {:error, {code, details}} -> {:error, code, details}
      {:ok, data} -> if fits?(data), do: {:ok, data}, else: {:error, :knowledge_result_too_large}
      error -> error
    end
  end

  # The subject, both base pointers and review metadata can all grow on
  # inheritance. Admit against their joint bound, not today's small response.
  def fits_citation?(row) do
    item = Map.merge(row, @metadata)

    [
      Map.take(item, [:habit_id, :habit_revision_id, :base_revision_id]),
      %{case_id: item.case_id, case_revision_id: item.case_revision_id, all_versions: false},
      %{case_id: item.case_id, case_revision_id: nil, all_versions: true}
    ]
    |> Enum.all?(&fits?(envelope(&1, [item], @cursor)))
  end

  defp fits_version?(detail, history, list) do
    head = Map.take(detail, [:case_id, :current_revision_id])

    fits?(detail) and fits?(envelope(head, [history], @cursor)) and
      fits?(envelope(%{}, [list], @cursor))
  end

  defp fits?(value) do
    limit = min(65_536, KnowledgeAPI.result_budget())

    Enum.all?(FastestMCP.supported_protocol_versions(), fn version ->
      KnowledgeAPI.encoded_size(value, protocol_version: version) <= limit
    end)
  end

  defp page(scope, header, rows, limit) do
    take_page(scope, header, rows, min(limit, length(rows)))
  end

  defp take_page(_, _, [_ | _], 0), do: {:error, :knowledge_result_too_large}

  defp take_page(scope, header, rows, count) do
    {items, rest} = Enum.split(rows, count)

    cursor =
      if rest != [],
        do: Phoenix.Token.sign(Endpoint, "case-page", {digest(scope), elem(List.last(items), 0)})

    data = envelope(header, Enum.map(items, &elem(&1, 1)), cursor)

    cond do
      fits?(data) -> {:ok, data}
      count <= 1 -> {:error, :knowledge_result_too_large}
      true -> take_page(scope, header, rows, div(count, 2))
    end
  end

  defp envelope(header, items, cursor),
    do: Map.merge(header, %{items: items, next_cursor: cursor})

  defp verify(_, nil), do: {:ok, nil}

  defp verify(scope, cursor) do
    expected = digest(scope)

    case Phoenix.Token.verify(Endpoint, "case-page", cursor, max_age: :infinity) do
      {:ok, {^expected, key}} -> {:ok, key}
      _ -> {:error, {:validation_error, %{"cursor" => ["invalid"]}}}
    end
  end

  defp digest(scope), do: :crypto.hash(:sha256, :erlang.term_to_binary(scope, [:deterministic]))
end
