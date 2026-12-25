defmodule RintoPMOWeb.V1.DraftBookContentPageTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.{Repo, Reviews}

  setup do
    markdown = String.duplicate("甲🙂\r\n", 2_000)
    {:ok, book} = Reviews.create_review(%{title: "Synthetic book"})
    {:ok, item} = RintoPMO.LegacyDraftFixture.create(book.id, %{title: "期限", markdown: markdown})
    path = "/api/v1/worksets/#{book.id}/documents/#{item.id}"
    mirror = "/api/v1/reviews/#{book.id}/documents/#{item.id}"
    %{book: book, item: item, path: path, mirror: mirror, markdown: markdown}
  end

  test "the same current reader returns bounded contiguous UTF-8 pages", c do
    first = read(c.conn, c.path)

    assert %{
             "workset_id" => book,
             "id" => item,
             "revision_id" => revision,
             "version" => 1,
             "content_source" => "dedicated",
             "next_cursor" => cursor
           } = first

    assert book == c.book.id and item == c.item.id
    assert is_binary(cursor)
    assert %{"data" => mirror} = c.conn |> get(c.mirror <> "?page=content") |> json_response(200)
    assert mirror["review_id"] == book and mirror["revision_id"] == revision

    pages = [first | remaining(c.conn, c.path, cursor)]
    assert List.last(pages)["next_cursor"] == nil
    assert Enum.all?(pages, &(&1["revision_id"] == revision and &1["version"] == 1))
    schema = openapi_page()
    for page <- [mirror | pages], do: assert({:ok, _} = JSV.validate(page, schema))

    parts = Enum.flat_map(pages, & &1["fragments"])
    title = Enum.filter(parts, &(&1["role"] == "title"))
    body = Enum.filter(parts, &(&1["role"] == "body"))
    assert reassemble(title) == "期限"
    assert reassemble(body) == c.markdown
    assert Enum.all?(parts, &is_binary(&1["block_id"]))
  end

  test "a valid current cursor cannot cross an alias or read history, and is discarded on head change",
       c do
    first = read(c.conn, c.path)
    chain = query(first["next_cursor"])

    assert %{"error" => "bad_request"} = c.conn |> get(c.mirror <> chain) |> json_response(400)

    assert %{"error" => "bad_request"} =
             c.conn
             |> get(c.path <> "/revisions/" <> first["revision_id"] <> chain)
             |> json_response(400)

    assert %{"error" => "bad_request"} =
             c.conn |> get(c.path <> "?page=content&page=content") |> json_response(400)

    assert %{"error" => "bad_request"} =
             c.conn
             |> get(c.path <> "?page=content&revision_id=" <> first["revision_id"])
             |> json_response(400)

    assert {:ok, _} =
             Reviews.DraftBook.update(
               {:web, c.current_actor.id, RintoPMO.Actors.actor_token_generation()},
               c.book.id,
               c.item.id,
               %{
                 "base_version" => 1,
                 "markdown" => "new head"
               }
             )

    assert %{"error" => "content_read_changed"} =
             failure =
             c.conn |> get(c.path <> chain) |> json_response(409)

    refute Map.has_key?(failure, "data")
    assert %{"version" => 2, "next_cursor" => nil} = read(c.conn, c.path)

    assert %{"error" => "unauthorized"} =
             build_conn() |> get(c.path <> chain) |> json_response(401)
  end

  test "a missing current snapshot cannot masquerade as an empty page or return old content", c do
    c.item |> Ecto.Changeset.change(version: 2) |> Repo.update!()

    assert %{"error" => "content_integrity_error"} =
             response =
             c.conn |> get(c.path <> "?page=content") |> json_response(500)

    refute Map.has_key?(response, "data")
  end

  defp read(conn, path),
    do: conn |> get(path <> "?page=content") |> json_response(200) |> Map.fetch!("data")

  defp remaining(_conn, _path, nil), do: []

  defp remaining(conn, path, cursor) do
    %{"data" => page} = conn |> get(path <> query(cursor)) |> json_response(200)
    [page | remaining(conn, path, page["next_cursor"])]
  end

  defp query(cursor), do: "?" <> URI.encode_query(%{page: "content", cursor: cursor})

  defp openapi_page do
    path = Path.expand("../../../../../../openapi.yaml", __DIR__)

    [spec] =
      :yamerl_constr.file(String.to_charlist(path), [:str_node_as_binary, map_node_format: :map])

    spec["components"]["schemas"]["DraftBookContentPage"]
    |> update_in(["properties", "next_cursor"], &nullable_string/1)
    |> update_in(["properties", "creator_id"], &nullable_string/1)
    |> JSV.build!()
  end

  defp nullable_string(schema),
    do: schema |> Map.delete("nullable") |> Map.put("type", ["string", "null"])

  defp reassemble(parts) do
    {_, text} =
      Enum.reduce(parts, {0, ""}, fn part, {offset, acc} ->
        assert part["start_byte"] == offset
        assert String.valid?(part["text"])
        assert part["end_byte"] == offset + byte_size(part["text"])
        {part["end_byte"], acc <> part["text"]}
      end)

    text
  end
end
