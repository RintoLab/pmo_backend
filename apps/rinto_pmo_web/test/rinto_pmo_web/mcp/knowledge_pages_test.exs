defmodule RintoPMOWeb.MCP.KnowledgePagesTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Knowledge.{Manuscripts, RevisionWrites}
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMO.Repo
  alias RintoPMOWeb.MCP.FixtureServer, as: Server
  alias RintoPMOWeb.MCPHelpers

  setup c do
    agent = insert(:multica_agent)
    grant = "tool:fact-register"
    {:ok, row, _} = MCPHelpers.issue(c.current_actor, agent.id, [grant])
    caller = {:mcp, agent.id, row.id, MapSet.new([grant])}
    body = String.duplicate("甲🙂正文\n\n", 1300) <> "末尾"

    assert {:ok, %{"id" => id, "revision_id" => revision}} =
             Manuscripts.register(caller, :fact, %{
               title: "Synthetic",
               markdown: body,
               request_id: "first"
             })

    %{agent: agent, id: id, revision: revision, body: body}
  end

  test "show-only and template-only recipients can independently page exact content", c do
    {_, show} = grant(c, ["tool:fact-show"])
    {_, template} = grant(c, ["resource_template:rinto://fact/{id}"])
    {_, both} = grant(c, ["tool:fact-show", "resource_template:rinto://fact/{id}"])

    selector = %{
      "page" => "content",
      "include_revisions" => true,
      "view" => "full",
      "revision_id" => c.revision
    }

    rid = c.revision

    assert %{"revision_id" => ^rid, "fragments" => parts, "next_cursor" => cursor} =
             page(c.id, selector, show)

    assert is_binary(cursor) and byte_size(cursor) < 2048

    assert Enum.all?(
             parts,
             &(String.valid?(&1["text"]) and
                 byte_size(&1["text"]) == &1["end_byte"] - &1["start_byte"])
           )

    source = fn cursor -> page(c.id, with_cursor(selector, cursor), show) end
    assert body_text(parts ++ tail(source, cursor)) == c.body

    reader = fn cursor -> resource(c.id, with_cursor(selector, cursor), template) end

    assert %{"revision_id" => ^rid, "fragments" => ^parts, "next_cursor" => resource_cursor} =
             reader.(nil)

    assert body_text(parts ++ tail(reader, resource_cursor)) == c.body
    assert {:error, _} = resource_read(c.id, selector, show)
    assert {:error, _} = call(c.id, selector, template)

    # Same credential does not make its resource cursor interchangeable with its tool cursor.
    cross = resource(c.id, selector, both)["next_cursor"]
    assert MCPHelpers.refusal!(call(c.id, with_cursor(selector, cross), both)) =~ "bad_request"
    assert MCPHelpers.refusal!(call(c.id, with_cursor(selector, cursor), both)) =~ "bad_request"

    assert MCPHelpers.refusal!(call(c.id, Map.delete(selector, "revision_id"), show)) =~
             "bad_request"
  end

  test "history carries identities only and authorization or pointer changes invalidate continuation",
       c do
    {row, show} = grant(c, ["tool:fact-show"])
    first = c.revision

    assert %{
             "pending_revision_id" => ^first,
             "current_revision_id" => nil,
             "revisions" => [version]
           } =
             page(c.id, %{"page" => "history", "include_revisions" => true}, show)

    assert %{"revision_id" => ^first} = version
    refute Map.has_key?(version, "blocks")
    assert MCPHelpers.refusal!(call(c.id, %{}, show)) =~ "not_found"

    selector = %{
      "page" => "content",
      "include_revisions" => true,
      "view" => "full",
      "revision_id" => first
    }

    cursor = page(c.id, selector, show)["next_cursor"]

    assert {:ok, _} =
             RevisionWrites.confirm(
               :fact,
               %{id: c.id, revision_id: first, expected_current_revision_id: nil},
               %{channel: "http_api", actor_id: c.current_actor.id}
             )

    refusal = MCPHelpers.refusal!(call(c.id, with_cursor(selector, cursor), show))
    assert refusal =~ "knowledge_read_changed"
    refute refusal =~ first

    next = page(c.id, selector, show)["next_cursor"]

    Repo.get!(Credential, row.id)
    |> Ecto.Changeset.change(capability_keys: ["tool:fact-list"], grant_revision: 2)
    |> Repo.update!()

    assert {:error, _} = call(c.id, with_cursor(selector, next), show)
  end

  test "a history window resumes after its last identity without leaking any body", c do
    keys = ~w(tool:fact-show tool:fact-propose_correction)
    {_, show} = grant(c, keys)
    first = c.revision

    assert {:ok, _} =
             RevisionWrites.confirm(
               :fact,
               %{id: c.id, revision_id: first, expected_current_revision_id: nil},
               %{channel: "http_api", actor_id: c.current_actor.id}
             )

    replacements =
      Enum.scan(1..52, nil, fn i, pending ->
        args = %{
          "id" => c.id,
          "base_revision_id" => first,
          "expected_pending_revision_id" => pending,
          "title" => "Next",
          "markdown" => "Snapshot #{i}",
          "request_id" => "history-#{i}"
        }

        assert {:ok, %{"revision_id" => rid}} =
                 MCPHelpers.call(Server, "fact-propose_correction", args, show)

        rid
      end)

    assert %{"revisions" => head, "next_cursor" => cursor} =
             page(c.id, %{"page" => "history", "include_revisions" => true}, show)

    assert length(head) == 50 and is_binary(cursor)

    assert %{"current_revision_id" => ^first, "revisions" => tail, "next_cursor" => nil} =
             page(
               c.id,
               %{"page" => "history", "include_revisions" => true, "cursor" => cursor},
               show
             )

    revisions = head ++ tail
    assert Enum.map(revisions, & &1["revision_id"]) == Enum.reverse([first | replacements])

    assert Enum.all?(revisions, fn r ->
             Enum.all?(~w(title markdown statement fragments), &(not Map.has_key?(r, &1)))
           end)
  end

  test "default list, show and template return a bounded visible summary; exact pages preserve source",
       c do
    prefix = "[Visible title](https://example.invalid/hidden-destination)\n\n"
    body = prefix <> String.duplicate("X", 65_536 - byte_size(prefix) - 4) <> "💡"
    assert byte_size(body) == 65_536

    keys =
      ~w(tool:fact-register tool:fact-list tool:fact-show tool:fact-propose_correction resource_template:rinto://fact/{id})

    {_, auth} = grant(c, keys)

    assert {:ok, %{"id" => id, "revision_id" => a}} =
             MCPHelpers.call(
               Server,
               "fact-register",
               %{"title" => "Large", "markdown" => body, "request_id" => "largest"},
               auth
             )

    assert {:ok, _} =
             RevisionWrites.confirm(
               :fact,
               %{id: id, revision_id: a, expected_current_revision_id: nil},
               %{channel: "http_api", actor_id: c.current_actor.id}
             )

    assert {:ok, %{"revision_id" => _}} =
             MCPHelpers.call(
               Server,
               "fact-propose_correction",
               %{
                 "id" => id,
                 "base_revision_id" => a,
                 "expected_pending_revision_id" => nil,
                 "title" => "Pending",
                 "markdown" => "Unapproved material",
                 "request_id" => "pending-large"
               },
               auth
             )

    assert {:ok, [%{revision_id: ^a, summary: text} = row]} =
             MCPHelpers.call(Server, "fact-list", %{"limit" => 1}, auth)

    assert String.starts_with?(text, "Visible title")
    assert byte_size(text) <= 640
    refute text =~ "hidden-destination"
    refute Map.has_key?(row, :markdown)
    assert %{"summary" => ^text, "revision_id" => ^a} = current = page(id, %{}, auth)
    assert resource(id, %{}, auth) == current
    refute Map.has_key?(current, "markdown")
    refute Map.has_key?(current, "pending_revision_id")

    # Single-object show has no 65,536 B app-layer cap (Plan v3 / Spec v4 §4.3);
    # exact single-revision reads keep the 24 KiB inline threshold and page=content.
    assert %{"revision_id" => ^a, "markdown" => ^body} = page(id, %{"view" => "full"}, auth)

    assert MCPHelpers.refusal!(
             call(id, %{"include_revisions" => true, "view" => "full", "revision_id" => a}, auth)
           ) =~ "knowledge_result_too_large"

    selectors = %{
      "page" => "content",
      "include_revisions" => true,
      "view" => "full",
      "revision_id" => a
    }

    read = fn cursor -> page(id, with_cursor(selectors, cursor), auth) end
    assert %{"fragments" => head, "next_cursor" => cursor} = read.(nil)
    assert body_text(head ++ tail(read, cursor)) == body
  end

  defp grant(c, keys) do
    {:ok, credential, token} = MCPHelpers.issue(c.current_actor, c.agent.id, keys)
    {credential, %{"authorization" => "Bearer " <> token}}
  end

  defp call(id, args, auth),
    do: MCPHelpers.call(Server, "fact-show", Map.put(args, "id", id), auth)

  defp page(id, args, auth) do
    assert {:ok, payload} = call(id, args, auth)
    payload |> JSON.encode!() |> JSON.decode!()
  end

  defp resource_read(id, args, auth) do
    base = "rinto://fact/#{id}"
    uri = if args == %{}, do: base, else: base <> "?" <> URI.encode_query(args)
    FastestMCP.read_resource(Server, uri, auth_input: auth)
  end

  defp resource(id, args, auth) do
    assert {:ok, %{contents: [%{content: text}]}} = resource_read(id, args, auth)
    JSON.decode!(text)
  end

  defp with_cursor(args, nil), do: args
  defp with_cursor(args, cursor), do: Map.put(args, "cursor", cursor)
  defp tail(_read, nil), do: []

  defp tail(read, cursor) do
    %{"fragments" => next, "next_cursor" => more} = read.(cursor)
    next ++ tail(read, more)
  end

  defp body_text(parts),
    do: parts |> Enum.filter(&(&1["role"] == "body")) |> Enum.map_join(& &1["text"])
end
