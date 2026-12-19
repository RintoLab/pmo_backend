defmodule RintoPMOWeb.MCP.CaseContextBudgetTest do
  use ExUnit.Case, async: true

  alias RintoPMO.Cases.Input
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{CaseContextBudget, ResourceAddress}

  @modern "2026-07-28"
  @legacy "2025-11-25"

  defp sample_entries(count) do
    base_time = ~U[2026-12-19 12:00:00.000000Z]

    entries =
      for i <- 1..count do
        id = UUIDv7.generate()
        edge_id = UUIDv7.generate()

        item = %{
          id: id,
          title: "中文标题 \"引号\" ##{i}",
          pending_delete: false,
          conditions: String.duplicate("条件\"转义\"", 20),
          decision: String.duplicate("决定\"结论\"", 20),
          rationale: String.duplicate("理由\"依据\"", 20),
          truncated_fields: []
        }

        {item, %{"t" => DateTime.to_iso8601(base_time), "id" => edge_id}}
      end

    %{
      entries: entries,
      has_more: true,
      query_fingerprint: {:case_context, :fact, UUIDv7.generate(), false}
    }
  end

  test "4-tier degradation: full page, tail-shrunk page with cursor, deferred, and omitted" do
    base = %{fact_id: UUIDv7.generate(), subject: "S", statement: "Body"}
    page = sample_entries(5)
    fetch = fn -> {:ok, page} end

    # Compute exact byte sizes for 5 items, 2 items, deferred, and base under modern tool_result
    opts = [protocol_version: @modern]

    tier1_candidate =
      Map.put(base, :case_context, RintoPMO.Cases.Reads.format_page(page))

    tier2_candidate =
      Map.put(
        base,
        :case_context,
        RintoPMO.Cases.Reads.format_page(%{
          entries: Enum.take(page.entries, 2),
          has_more: true,
          query_fingerprint: page.query_fingerprint
        })
      )

    deferred_candidate = Map.put(base, :case_context, %{status: "deferred"})

    size_tier1 = KnowledgeAPI.tool_result_bytes(tier1_candidate, opts)
    size_tier2 = KnowledgeAPI.tool_result_bytes(tier2_candidate, opts)
    size_deferred = KnowledgeAPI.tool_result_bytes(deferred_candidate, opts)
    size_base = KnowledgeAPI.tool_result_bytes(base, opts)

    # Tier 1: full 5 items fit
    res1 =
      CaseContextBudget.fit_context(
        base,
        fetch,
        &(KnowledgeAPI.tool_result_bytes(&1, opts) <= size_tier1)
      )

    assert length(res1.case_context.items) == 5
    assert is_binary(res1.case_context.next_cursor)

    # Tier 2: shrink to 2 items and recompute cursor from item 2
    res2 =
      CaseContextBudget.fit_context(
        base,
        fetch,
        &(KnowledgeAPI.tool_result_bytes(&1, opts) <= size_tier2)
      )

    assert length(res2.case_context.items) == 2
    {_item2, expected_sort} = Enum.at(page.entries, 1)

    assert res2.case_context.next_cursor ==
             Input.encode_cursor(page.query_fingerprint, expected_sort)

    # Tier 3: only deferred fits
    res3 =
      CaseContextBudget.fit_context(
        base,
        fetch,
        &(KnowledgeAPI.tool_result_bytes(&1, opts) <= size_deferred)
      )

    assert res3.case_context == %{status: "deferred"}

    # Tier 4: not even deferred fits -> omit case_context completely
    res4 =
      CaseContextBudget.fit_context(
        base,
        fetch,
        &(KnowledgeAPI.tool_result_bytes(&1, opts) <= size_base)
      )

    refute Map.has_key?(res4, :case_context)
    assert res4 == base
  end

  test "Serializer.resource_result/4 accounts for canonical URI, query selectors, and escaping on both protocols" do
    fact_id = UUIDv7.generate()
    uri_plain = ResourceAddress.uri("fact", fact_id, %{})
    uri_full_hist = ResourceAddress.uri("fact", fact_id, %{view: "full", include_revisions: true})
    payload = %{fact_id: fact_id, statement: "中文\"带引号\"内容"}

    for version <- [@modern, @legacy] do
      opts = [protocol_version: version]
      plain_bytes = KnowledgeAPI.resource_result_bytes(payload, uri_plain, opts)
      full_hist_bytes = KnowledgeAPI.resource_result_bytes(payload, uri_full_hist, opts)
      # Canonical URI with ?view=full&include_revisions=true adds exact wire bytes
      assert full_hist_bytes > plain_bytes
    end
  end

  test "auxiliary fetch or measurement exceptions never fail the base knowledge response" do
    base = %{fact_id: UUIDv7.generate(), subject: "Readable Fact"}

    # Fetch raises -> degrades to unavailable
    res_unavail =
      CaseContextBudget.fit_context(base, fn -> raise "db timeout" end, fn _ -> true end)

    assert res_unavail.case_context == %{status: "unavailable"}

    # Fetch raises AND fit_fn returns false -> degrades to Tier 4 (omit)
    res_omit =
      CaseContextBudget.fit_context(base, fn -> raise "db timeout" end, fn _ -> false end)

    assert res_omit == base

    # Fit/measurement function itself raises -> degrades safely to base without raising!
    res_measure_err =
      CaseContextBudget.fit_context(base, fn -> {:ok, sample_entries(1)} end, fn _ ->
        raise "serializer crash"
      end)

    assert res_measure_err == base
  end

  test "standalone fit_page shrinks from tail and returns case_result_too_large when even 1 item exceeds budget" do
    page = sample_entries(3)
    opts = [protocol_version: @modern]

    one_item_page =
      RintoPMO.Cases.Reads.format_page(%{
        entries: Enum.take(page.entries, 1),
        has_more: true,
        query_fingerprint: page.query_fingerprint
      })

    one_item_bytes = KnowledgeAPI.tool_result_bytes(one_item_page, opts)

    # Fits 1 item -> shrinks from 3 to 1 and sets cursor on item 1
    assert {:ok, shrunk} =
             CaseContextBudget.fit_page(
               page,
               opts,
               &(KnowledgeAPI.tool_result_bytes(&1, opts) <= one_item_bytes)
             )

    assert length(shrunk.items) == 1
    assert is_binary(shrunk.next_cursor)

    # Even 1 item too big -> explicit case_result_too_large (never empty page!)
    assert {:error, :case_result_too_large, %{required_bytes: _, available_bytes: _}} =
             CaseContextBudget.fit_page(page, opts, fn _ -> false end)
  end
end
