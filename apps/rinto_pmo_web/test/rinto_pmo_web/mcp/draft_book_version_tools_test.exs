defmodule RintoPMOWeb.MCP.DraftBookVersionToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.Reviews
  alias RintoPMOWeb.MCP.Servers.All

  test "five published actions are independent of each other and of the required full-text read",
       c do
    {:ok, book} = Reviews.create_review(%{title: "Exact version tools"})
    book_arg = %{"draft_book_id" => book.id}
    write = auth(c, ~w(document_create document_update))

    assert {:ok, %{"id" => item, "version" => 1}} =
             invoke(
               "document_create",
               Map.merge(book_arg, %{"title" => "First", "markdown" => "甲🙂甲🙂"}),
               write
             )

    args = Map.put(book_arg, "document_id", item)

    reads_directory = auth(c, ["list_revisions"])

    assert {:ok, %{"revisions" => [%{"id" => v1, "version" => 1} = row]}} =
             invoke("list_revisions", args, reads_directory)

    refute Map.has_key?(row, "markdown")
    refute Map.has_key?(row, "blocks")

    exact = Map.put(args, "revision_id", v1)
    history = auth(c, ["get_revision"])

    assert {:ok, %{"markdown" => "甲🙂甲🙂", "blocks" => [_, %{"block_id" => block}]}} =
             invoke("get_revision", exact, history)

    refute match?({:ok, %{"markdown" => _}}, invoke("get_revision", exact, reads_directory))

    create = auth(c, ~w(create_annotation show_document))
    no_full = auth(c, ["create_annotation"])

    note =
      Map.merge(exact, %{
        "block_id" => block,
        "selection" => %{"start" => 7, "end" => 14, "quote" => "甲🙂"},
        "content" => "first note"
      })

    assert refusal!(invoke("create_annotation", note, no_full)) =~ "(forbidden)"

    assert {:ok, %{"annotation_id" => root, "selected_text" => "甲🙂"}} =
             invoke("create_annotation", note, create)

    refute match?({:ok, %{"annotations" => _}}, invoke("list_annotations", exact, create))

    assert {:ok, %{"version" => 2}} =
             invoke(
               "document_update",
               Map.merge(args, %{"base_version" => 1, "title" => "New title"}),
               write
             )

    current_only = auth(c, ~w(list_annotations reply_annotation show_document))
    assert refusal!(invoke("list_annotations", exact, current_only)) =~ "(not_found)"
    reply = auth(c, ~w(reply_annotation get_revision))
    reply_args = Map.merge(exact, %{"annotation_id" => root, "content" => "reply on old version"})

    assert {:ok, %{"annotation_id" => ^root, "revision_id" => ^v1}} =
             invoke("reply_annotation", reply_args, reply)

    list = auth(c, ~w(list_annotations get_revision))

    assert {:ok,
            %{
              "annotations" => [
                %{"annotation_id" => ^root, "replies" => [%{"content" => "reply on old version"}]}
              ]
            }} =
             invoke("list_annotations", exact, list)
  end

  defp invoke(suffix, args, input), do: call(All, "draft_book-" <> suffix, args, input)

  defp auth(c, suffixes) do
    keys = Enum.map(suffixes, &"tool:draft_book-#{&1}")
    {:ok, _credential, token} = issue(c.human_actor, c.current_actor.id, keys)
    %{"authorization" => "Bearer " <> token}
  end
end
