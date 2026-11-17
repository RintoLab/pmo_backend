defmodule RintoPMOWeb.MCP.WorksetToolsTest do
  use RintoPMOWeb.ConnCase, async: true
  import RintoPMOWeb.MCPHelpers
  alias RintoPMO.Reviews
  alias RintoPMOWeb.MCP.Toolsets

  setup do
    %{server: Toolsets.server(:all)}
  end

  test "legacy aliases share worksets and preserve arbitrary metadata", %{server: server} do
    meta = %{"workset_id" => "user context", "review_id" => ["keep", nil]}

    assert {:ok, %{"id" => id, "meta" => ^meta}} =
             call(server, "workset_create", %{"title" => "Investigation", "meta" => meta})

    assert {:ok, %{"id" => document_id, "review_id" => ^id} = legacy} =
             call(server, "review_document_create", %{"review_id" => id, "title" => "Evidence"})

    refute Map.has_key?(legacy, "workset_id")

    assert {:ok, %{"workset_id" => ^id} = document} =
             call(server, "workset_document_show", %{
               "workset_id" => id,
               "document_id" => document_id
             })

    refute Map.has_key?(document, "review_id")

    assert {:ok, %{"meta" => ^meta, "documents" => [%{"review_id" => ^id}]}} =
             call(server, "review_show", %{"review_id" => id})

    assert {:ok, %{"documents" => [%{"review_id" => ^id}]}} =
             call(server, "review_document_list", %{"review_id" => id})
  end

  test "every toolset can save and discover cross-session meta as JSON" do
    for toolset <- Toolsets.toolsets() do
      server = Toolsets.server(toolset)
      title = "Meta for #{toolset}"
      meta = %{"repository" => "rinto/pmo", "branch" => "main", "refs" => ["task-1", nil]}

      assert {:ok, %{"id" => id, "meta" => ^meta}} =
               call(server, "workset_create", %{"title" => title, "meta" => meta})

      assert {:ok, %{"worksets" => [%{"id" => ^id, "meta" => ^meta}]}} =
               call(server, "workset_list", %{"q" => title})

      assert {:ok, %{"meta" => ^meta}} =
               call(server, "workset_update", %{"workset_id" => id, "description" => "Updated"})

      for replacement <- [%{"purpose" => "Follow-up"}, ["main", 1], false, 0, "", nil] do
        assert {:ok, %{"meta" => ^replacement}} =
                 call(server, "workset_update", %{"workset_id" => id, "meta" => replacement})

        assert {:ok, %{"worksets" => [%{"meta" => ^replacement}]}} =
                 call(server, "workset_list", %{"q" => title})
      end
    end
  end

  test "review completion and reopening need no project", %{server: server} do
    assert {:ok, %{"id" => id, "status" => "open"} = review} =
             call(server, "workset_create", %{"title" => "Manual audit"})

    refute Map.has_key?(review, "project")
    refute Map.has_key?(review, "project_id")
    assert RintoPMO.Repo.aggregate("projects", :count) == 0

    assert {:ok, %{"status" => "completed"}} =
             call(server, "workset_update", %{"workset_id" => id, "status" => "completed"})

    assert {:ok, %{"worksets" => []}} = call(server, "workset_list", %{"status" => "open"})

    assert {:ok, %{"worksets" => [%{"id" => ^id}]}} =
             call(server, "workset_list", %{"status" => "completed"})

    assert {:ok, %{"status" => "open"}} =
             call(server, "workset_update", %{"workset_id" => id, "status" => "open"})

    for status <- ["pending", "all"] do
      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(server, "workset_update", %{"workset_id" => id, "status" => status})
    end
  end

  test "every toolset defaults to open and supports completed or all statuses" do
    {:ok, open} = Reviews.create_review(%{title: "Open review"})
    {:ok, completed} = Reviews.create_review(%{title: "Finished review", status: :completed})
    {:ok, archived} = Reviews.create_review(%{title: "Archived review"})
    {:ok, _} = Reviews.set_archived(archived.id, true)

    for toolset <- Toolsets.toolsets() do
      server = Toolsets.server(toolset)

      for args <- [%{}, %{"status" => "open"}] do
        assert {:ok, %{"worksets" => [%{"id" => id, "status" => "open"}]}} =
                 call(server, "workset_list", args)

        assert id == open.id
      end

      assert {:ok, %{"worksets" => [%{"id" => id, "status" => "completed"}]}} =
               call(server, "workset_list", %{"status" => "completed"})

      assert id == completed.id

      assert {:ok, %{"worksets" => reviews}} = call(server, "workset_list", %{"status" => "all"})
      assert Enum.sort(Enum.map(reviews, & &1["id"])) == Enum.sort([open.id, completed.id])

      for status <- ["pending", nil] do
        assert {:error, %FastestMCP.Error{code: :invalid_params}} =
                 call(server, "workset_list", %{"status" => status})
      end

      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(server, "workset_create", %{"title" => "Invalid status", "status" => "all"})
    end
  end

  test "status filters compose with archive and text filters", %{server: server} do
    {:ok, open} = Reviews.create_review(%{title: "Target open"})
    {:ok, completed} = Reviews.create_review(%{title: "Target finished", status: :completed})
    {:ok, other} = Reviews.create_review(%{title: "Other", status: :completed})
    {:ok, _live} = Reviews.create_review(%{title: "Target live", status: :completed})

    for review <- [open, completed, other], do: Reviews.set_archived(review.id, true)

    assert {:ok, %{"worksets" => [%{"id" => id}]}} =
             call(server, "workset_list", %{"archived" => true})

    assert id == open.id

    assert {:ok, %{"worksets" => reviews}} =
             call(server, "workset_list", %{"status" => "all", "archived" => true})

    assert Enum.sort(Enum.map(reviews, & &1["id"])) ==
             Enum.sort([open.id, completed.id, other.id])

    assert {:ok, %{"worksets" => reviews}} =
             call(server, "workset_list", %{
               "status" => "all",
               "archived" => true,
               "q" => "Target"
             })

    assert Enum.sort(Enum.map(reviews, & &1["id"])) == Enum.sort([open.id, completed.id])

    assert {:ok, %{"worksets" => [%{"id" => id}]}} =
             call(server, "workset_list", %{
               "status" => "completed",
               "archived" => true,
               "q" => "Target"
             })

    assert id == completed.id
  end

  test "every toolset can maintain review notes without a topic" do
    for toolset <- Toolsets.toolsets() do
      server = Toolsets.server(toolset)

      assert {:ok, %{"id" => id, "documents" => [], "status" => "open"}} =
               call(server, "workset_create", %{
                 "title" => "Review"
               })

      assert {:ok, %{"id" => document_id, "version" => 1}} =
               call(server, "workset_document_create", %{
                 "workset_id" => id,
                 "title" => "Roadmap",
                 "markdown" => "# Start"
               })

      args = %{"workset_id" => id, "document_id" => document_id}

      assert {:ok, %{"version" => 2}} =
               call(
                 server,
                 "workset_document_update",
                 Map.merge(args, %{"base_version" => 1, "markdown" => "# Continue"})
               )

      assert {:ok, %{"markdown" => "# Continue", "version" => 2}} =
               call(server, "workset_document_show", args)

      assert {:ok, %{"documents" => [summary]}} =
               call(server, "workset_show", %{"workset_id" => id})

      refute Map.has_key?(summary, "markdown")

      assert {:ok, %{"revisions" => [_, %{"id" => revision_id}]}} =
               call(server, "workset_document_revisions", args)

      assert {:ok, %{"markdown" => "# Start"}} =
               call(
                 server,
                 "workset_document_revision",
                 Map.put(args, "revision_id", revision_id)
               )
    end

    assert RintoPMO.Repo.aggregate("documents", :count) == 0
    assert RintoPMO.Repo.aggregate("conversations", :count) == 0
    assert RintoPMO.Repo.aggregate("oban_jobs", :count) == 0
  end

  test "conflicts and archive guards survive MCP as tool errors", %{
    server: server
  } do
    {:ok, review} = Reviews.create_review(%{title: "Review"})
    {:ok, document} = Reviews.create_document(review.id, %{title: "Notes"})

    args = %{
      "workset_id" => review.id,
      "document_id" => document.id,
      "base_version" => 1,
      "markdown" => "saved"
    }

    assert {:ok, %{"version" => 2}} = call(server, "workset_document_update", args)

    assert call(server, "workset_document_update", args) |> refusal!() =~
             "409 (stale_review_document)"

    assert {:ok, %{"archived_at" => archived}} =
             call(server, "workset_archive", %{"workset_id" => review.id})

    assert archived

    assert call(server, "workset_document_update", Map.put(args, "base_version", 2)) |> refusal!() =~
             "409 (review_archived)"

    assert {:ok, %{"worksets" => []}} = call(server, "workset_list", %{})

    assert {:ok, %{"worksets" => [_]}} =
             call(server, "workset_list", %{"archived" => true})

    assert {:ok, %{"archived_at" => nil}} =
             call(server, "workset_restore", %{"workset_id" => review.id})

    assert {:ok, %{"title" => "Renamed"}} =
             call(server, "workset_update", %{"workset_id" => review.id, "title" => "Renamed"})

    assert {:ok, %{"documents" => [_]}} =
             call(server, "workset_document_list", %{"workset_id" => review.id, "q" => "saved"})

    assert call(server, "workset_document_show", %{
             "workset_id" => UUIDv7.generate(),
             "document_id" => document.id
           })
           |> refusal!() =~ "404"
  end
end
