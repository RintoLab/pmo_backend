defmodule RintoPMOWeb.MCP.DraftBookContentPageTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias FastestMCP.Tools.Result
  alias RintoPMO.{MCPCredentials, Reviews}
  alias RintoPMOWeb.MCP.FixtureServer

  @tool "draft_book-show_document"

  test "show-only credentials can read the entire current draft while no history key is granted",
       c do
    body = String.duplicate("甲🙂\r\n", 4_000)
    {:ok, book} = Reviews.create_review(%{title: "Synthetic book"})

    {:ok, item} =
      RintoPMO.LegacyDraftFixture.create(book.id, %{title: "Synthetic draft", markdown: body})

    {cred, input} = show_only(c)
    {_, other} = show_only(c)
    args = %{"draft_book_id" => book.id, "document_id" => item.id}

    assert {:ok, %Result{is_error: true, structured_content: too_large}} = read(input, args)
    assert to_string(too_large[:code] || too_large["code"]) == "content_result_too_large"
    assert (too_large[:page] || too_large["page"]) == "content"

    paged = Map.put(args, "page", "content")
    assert {:ok, %{"next_cursor" => cursor} = first} = read(input, paged)
    assert is_binary(cursor)
    next = Map.put(paged, "cursor", cursor)
    assert refusal!(read(other, next)) =~ "(bad_request)"
    assert refusal!(read(input, Map.put(args, "cursor", cursor))) =~ "(bad_request)"

    pages = [first | remaining(input, paged, cursor)]
    assert Enum.all?(pages, &(&1["revision_id"] == first["revision_id"]))
    assert List.last(pages)["next_cursor"] == nil

    rebuilt =
      pages
      |> Enum.flat_map(& &1["fragments"])
      |> Enum.filter(&(&1["role"] == "body"))
      |> Enum.map_join(& &1["text"])

    assert rebuilt == body

    assert {:ok, _} =
             Reviews.DraftBook.update(
               {:web, c.human_actor.id, RintoPMO.Actors.actor_token_generation()},
               book.id,
               item.id,
               %{
                 "base_version" => 1,
                 "markdown" => "new head"
               }
             )

    assert {:ok, %Result{is_error: true, structured_content: changed}} = read(input, next)

    assert Map.new(changed, fn {key, value} -> {to_string(key), to_string(value)} end) == %{
             "code" => "content_read_changed"
           }

    assert {:ok, %{"version" => 2, "next_cursor" => nil}} = read(input, paged)
    assert :ok = MCPCredentials.revoke(c.human_actor, cred.id)
    assert {:error, %FastestMCP.Error{code: :unauthorized}} = read(input, next)
  end

  defp show_only(c) do
    {:ok, credential, token} = issue(c.human_actor, c.current_actor.id, ["tool:" <> @tool])
    {credential, %{"authorization" => "Bearer " <> token}}
  end

  defp read(input, args), do: call(FixtureServer, @tool, args, input)

  defp remaining(_input, _args, nil), do: []

  defp remaining(input, args, cursor) do
    {:ok, page} = read(input, Map.put(args, "cursor", cursor))
    [page | remaining(input, args, page["next_cursor"])]
  end
end
