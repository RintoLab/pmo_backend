defmodule RintoPMOWeb.V1.DraftBookSearchHTTPTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.{Actors, Reviews}
  alias RintoPMO.Knowledge.{Facts, Habits}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Reviews.DraftBook
  alias RintoPMOWeb.Endpoint

  setup do
    owner = insert(:human_profile)
    caller = {:web, owner.id, Actors.actor_token_generation()}
    {:ok, book} = Reviews.create_review(%{title: "Synthetic HTTP search"})

    # Use the actual endpoint's HTTP options through the Phoenix adapter. Do
    # not put a second copy of its request-line limit in the test listener.
    http = Keyword.merge(Endpoint.config(:http), ip: {127, 0, 0, 1}, port: 0, startup_log: false)
    [spec] = Bandit.PhoenixAdapter.child_specs(Endpoint, otp_app: :rinto_pmo_web, http: http)
    listener = start_supervised!(spec)
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
    %{url: "http://127.0.0.1:#{port}", caller: caller, book: book.id}
  end

  test "maximum UTF-8 keywords work over HTTP/1.1 on the first page and with a cursor", c do
    reviewed = String.duplicate("甲", 1_365) <> "a"
    fully_encoded = String.duplicate("甲", 1_364) <> "💡"

    for {keyword, wire_bytes} <- [{reviewed, 12_360}, {fully_encoded, 12_362}] do
      assert byte_size(keyword) == 4_096
      ids = seed_matches(c, keyword)
      first = target(keyword, 20)
      assert line_size(first) == wire_bytes

      assert %{status: 200, body: %{"data" => %{"total" => 2, "items" => items}}} =
               search(c, first)

      assert Enum.map(items, & &1["document_id"]) == ids
      assert_paging(c, keyword, ids)
    end
  end

  test "the longer request line does not raise the query length limit or remove the wire cap",
       c do
    max_encoded = String.duplicate("甲", 1_364) <> "💡"
    over_term_limit = target(max_encoded <> "a", 50)

    assert %{status: 422, body: %{"error" => "validation_error", "details" => %{"q" => [_]}}} =
             search(c, over_term_limit)

    # The full wire budget for an encoded 4 KiB term and a 2 KiB URL-safe
    # cursor fits. This synthetic invalid cursor must reach the controller.
    budget = target(max_encoded, 50, String.duplicate("A", 2_048))
    assert line_size(budget) == 14_418
    assert %{status: 400, body: %{"error" => "bad_request"}} = search(c, budget)

    over_wire_limit = target(String.duplicate("甲", 2_000), 50)
    assert line_size(over_wire_limit) > 16_384
    assert %{status: 414} = search(c, over_wire_limit)
  end

  test "a longest encoded query and its real cursor work across both sources", c do
    keyword = String.duplicate("甲", 1_364) <> "💡"
    [_, _] = seed_matches(c, keyword)

    assert {:ok, requirement} =
             RintoPMO.Factory.create_requirement_fixture(%{
               title: "Synthetic requirement",
               description: keyword
             })

    sources = "draft_book_item,requirement_body"
    base = "/api/v1/business-search?" <> URI.encode_query(q: keyword, sources: sources, limit: 2)

    assert %{status: 200, body: %{"data" => %{"total" => 3, "next_cursor" => cursor}}} =
             search(c, base)

    next = base <> "&" <> URI.encode_query(cursor: cursor)
    assert line_size(next) < 16_384

    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "items" => [%{"source" => "requirement_body", "id" => id}],
                 "next_cursor" => nil
               }
             }
           } = search(c, next)

    assert id == requirement.id
  end

  test "4096 encoded bytes plus a real cursor fit when all four sources are selected", c do
    keyword = String.duplicate("甲", 1_364) <> "💡"
    [_, _] = seed_matches(c, keyword)

    assert {:ok, _} =
             RintoPMO.Factory.create_requirement_fixture(%{
               title: "Requirement",
               description: keyword
             })

    audit = %{actor_id: insert(:multica_agent).id, channel: "mcp"}

    for {context, type} <- [{Facts, "fact"}, {Habits, "habit"}] do
      key = type <> "_id"

      assert {:ok, %{^key => id, "pending_revision_id" => revision}} =
               LegacyKnowledgeFixture.register(
                 context,
                 %{subject: type, statement: keyword, request_id: "wire"},
                 audit
               )

      assert {:ok, _} =
               context.confirm(
                 %{id: id, revision_id: revision, expected_current_revision_id: nil},
                 audit
               )
    end

    sources = "draft_book_item,requirement_body,fact,habit"
    base = "/api/v1/business-search?" <> URI.encode_query(q: keyword, sources: sources, limit: 3)
    assert line_size(base) > 12_288

    assert %{status: 200, body: %{"data" => %{"total" => 5, "next_cursor" => cursor}}} =
             search(c, base)

    assert is_binary(cursor) and byte_size(cursor) <= 2_048
    next = base <> "&" <> URI.encode_query(cursor: cursor)
    assert line_size(next) < 16_384

    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "total" => 5,
                 "items" => [%{"source" => "fact"}, %{"source" => "habit"}],
                 "next_cursor" => nil
               }
             }
           } = search(c, next)
  end

  defp seed_matches(c, keyword) do
    for suffix <- ["First", "Second"] do
      attrs = %{title: suffix, markdown: keyword <> "\n\n" <> suffix}
      assert {:ok, item} = DraftBook.create(c.caller, c.book, attrs)
      item.id
    end
  end

  defp assert_paging(c, keyword, [first, second]) do
    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "total" => 2,
                 "items" => [%{"document_id" => ^first}],
                 "next_cursor" => cursor
               }
             }
           } = search(c, target(keyword, 1))

    assert is_binary(cursor) and byte_size(cursor) in 1..2_048
    next = target(keyword, 1, cursor)
    assert line_size(next) > 10_000

    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "total" => 2,
                 "items" => [%{"document_id" => ^second}],
                 "next_cursor" => nil
               }
             }
           } = search(c, next)
  end

  defp target(keyword, limit, cursor \\ nil) do
    params = [q: keyword, sources: "draft_book_item", limit: limit]
    params = if cursor, do: Keyword.put(params, :cursor, cursor), else: params
    "/api/v1/business-search?" <> URI.encode_query(params)
  end

  defp line_size(target), do: byte_size("GET #{target} HTTP/1.1\r\n")

  defp search(ctx, target) do
    Req.get!(ctx.url <> target,
      auth: {:bearer, Actors.configured_token()},
      retry: false,
      connect_options: [protocols: [:http1]]
    )
  end
end
