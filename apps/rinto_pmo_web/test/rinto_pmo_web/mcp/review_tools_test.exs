defmodule RintoPMOWeb.MCP.ReviewToolsTest do
  use RintoPMOWeb.ConnCase, async: true
  import RintoPMOWeb.MCPHelpers
  alias RintoPMO.Reviews
  alias RintoPMOWeb.MCP.Toolsets

  setup do
    project = insert(:project)
    %{project: project, server: Toolsets.server(:all)}
  end

  test "every toolset can maintain review notes without a topic", %{project: project} do
    for toolset <- Toolsets.toolsets() do
      server = Toolsets.server(toolset)

      assert {:ok, %{"id" => id, "documents" => []}} =
               call(server, "review_create", %{
                 "project_slug" => project.slug,
                 "title" => "Review"
               })

      assert {:ok, %{"id" => document_id, "version" => 1}} =
               call(server, "review_document_create", %{
                 "review_id" => id,
                 "title" => "Roadmap",
                 "markdown" => "# Start"
               })

      args = %{"review_id" => id, "document_id" => document_id}

      assert {:ok, %{"version" => 2}} =
               call(
                 server,
                 "review_document_update",
                 Map.merge(args, %{"base_version" => 1, "markdown" => "# Continue"})
               )

      assert {:ok, %{"markdown" => "# Continue", "version" => 2}} =
               call(server, "review_document_show", args)

      assert {:ok, %{"documents" => [summary]}} =
               call(server, "review_show", %{"review_id" => id})

      refute Map.has_key?(summary, "markdown")

      assert {:ok, %{"revisions" => [_, %{"id" => revision_id}]}} =
               call(server, "review_document_revisions", args)

      assert {:ok, %{"markdown" => "# Start"}} =
               call(server, "review_document_revision", Map.put(args, "revision_id", revision_id))
    end

    assert RintoPMO.Repo.aggregate("documents", :count) == 0
    assert RintoPMO.Repo.aggregate("conversations", :count) == 0
    assert RintoPMO.Repo.aggregate("oban_jobs", :count) == 0
  end

  test "conflicts and archive guards survive MCP as tool errors", %{
    server: server,
    project: project
  } do
    {:ok, review} = Reviews.create_review(project, %{title: "Review"})
    {:ok, document} = Reviews.create_document(review.id, %{title: "Notes"})

    args = %{
      "review_id" => review.id,
      "document_id" => document.id,
      "base_version" => 1,
      "markdown" => "saved"
    }

    assert {:ok, %{"version" => 2}} = call(server, "review_document_update", args)

    assert call(server, "review_document_update", args) |> refusal!() =~
             "409 (stale_review_document)"

    assert {:ok, %{"archived_at" => archived}} =
             call(server, "review_archive", %{"review_id" => review.id})

    assert archived

    assert call(server, "review_document_update", Map.put(args, "base_version", 2)) |> refusal!() =~
             "409 (review_archived)"

    assert {:ok, %{"reviews" => []}} = call(server, "review_list", %{})

    assert {:ok, %{"reviews" => [_]}} =
             call(server, "review_list", %{"archived" => true, "project_slug" => project.slug})

    assert {:ok, %{"archived_at" => nil}} =
             call(server, "review_restore", %{"review_id" => review.id})

    assert {:ok, %{"title" => "Renamed"}} =
             call(server, "review_update", %{"review_id" => review.id, "title" => "Renamed"})

    assert {:ok, %{"documents" => [_]}} =
             call(server, "review_document_list", %{"review_id" => review.id, "q" => "saved"})

    assert call(server, "review_document_show", %{
             "review_id" => UUIDv7.generate(),
             "document_id" => document.id
           })
           |> refusal!() =~ "404"
  end
end
