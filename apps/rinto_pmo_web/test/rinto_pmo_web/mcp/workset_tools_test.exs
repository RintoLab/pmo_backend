defmodule RintoPMOWeb.MCP.WorksetToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true
  import RintoPMOWeb.MCPHelpers
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  setup do
    %{server: All}
  end

  test "saves and discovers cross-session meta as JSON", %{server: server} do
    title = "Follow-up context"
    meta = %{"repository" => "rinto/pmo", "branch" => "main", "refs" => ["task-1", nil]}

    assert {:ok, %{"id" => id, "meta" => ^meta}} =
             call(server, "draft_book-create", %{"title" => title, "meta" => meta})

    assert {:ok, %{"draft_books" => [%{"id" => ^id, "meta" => ^meta}]}} =
             call(server, "draft_book-list", %{"q" => title})

    assert {:ok, %{"meta" => ^meta}} =
             call(server, "draft_book-update", %{
               "draft_book_id" => id,
               "description" => "Updated"
             })

    for replacement <- [%{"purpose" => "Follow-up"}, ["main", 1], false, 0, "", nil] do
      assert {:ok, %{"meta" => ^replacement}} =
               call(server, "draft_book-update", %{"draft_book_id" => id, "meta" => replacement})

      assert {:ok, %{"draft_books" => [%{"meta" => ^replacement}]}} =
               call(server, "draft_book-list", %{"q" => title})
    end
  end
end
