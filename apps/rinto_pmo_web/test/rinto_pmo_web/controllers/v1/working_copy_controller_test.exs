defmodule RintoPMOWeb.V1.WorkingCopyControllerTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers, only: [call: 3]

  alias RintoPMO.{Annotations, AnnotationsMock, Documents, DocumentsMock}
  alias RintoPMOWeb.MCP.FixtureServer

  test "owner publishes only the title of an agent's unified title and body edit", c do
    stub_with(DocumentsMock, Documents)
    stub_with(AnnotationsMock, Annotations)

    {:ok, doc} =
      Documents.create_document(%{
        title: "Guide",
        markdown: "Original",
        requirement_id: insert(:requirement).id,
        actor_id: c.human_actor.id
      })

    base = doc.latest_revision.id
    [_title, block] = doc.latest_revision.blocks
    id = doc.id
    url = "/api/v1/documents/#{id}"
    owner = fn -> authenticate(build_conn()) end

    assert %{"data" => []} = json_response(get(owner.(), url <> "/proposals"), 200)

    assert %{"error" => "validation_error"} =
             json_response(
               post(owner.(), url <> "/commit", %{
                 "base_revision_id" => base,
                 "scope" => "requirement",
                 "scope_binding_id" => doc.scope_binding_id,
                 "expected_requirement_id" => doc.requirement_id,
                 "proposal_ids" => [UUIDv7.generate()]
               }),
               422
             )

    assert %{
             "data" => %{
               "outcome" => "published",
               "revision" => %{"id" => head, "parent_id" => ^base}
             }
           } =
             json_response(
               put(owner.(), url <> "/content", %{
                 "base_revision_id" => base,
                 "title" => "Draft title",
                 "scope" => "requirement",
                 "scope_binding_id" => doc.scope_binding_id,
                 "expected_requirement_id" => doc.requirement_id
               }),
               201
             )

    assert %{"data" => %{"revision_id" => ^base, "title" => "Guide"}} =
             json_response(get(owner.(), url <> "/content?revision_id=#{base}"), 200)

    assert %{"data" => %{"revision_id" => ^head, "title" => "Draft title"}} =
             json_response(get(owner.(), url <> "/content"), 200)

    assert {:ok, _} = Documents.formalize_document(doc)

    args = %{
      "document_id" => id,
      "base_revision_id" => head,
      "title" => "Formal title",
      "scope" => "requirement",
      "scope_binding_id" => doc.scope_binding_id,
      "expected_requirement_id" => doc.requirement_id,
      "expected_mode" => "manual",
      "intent" => "proposal_only",
      "working_copy_id" => nil,
      "working_copy_version" => 0,
      "block_ops" => [
        %{"op" => "update", "block_id" => block.block_id, "content" => "Candidate text"}
      ]
    }

    assert {:ok, %{outcome: :working_copy_saved, working_copy: %{version: 1}}} =
             call(FixtureServer, "document-update_content", args)

    assert {:ok,
            %{
              current_revision_id: ^head,
              title: "Draft title",
              revisions: [_, _],
              working_copies: [summary]
            } = show} =
             call(FixtureServer, "document-show", %{"document_id" => id})

    refute Map.has_key?(show, :blocks)
    assert summary.actor_id == c.current_actor.id
    refute Map.has_key?(summary, :blocks)

    assert %{
             "data" => %{
               "working_copies" => [%{"actor_id" => modifier, "title" => "Formal title"}]
             }
           } =
             json_response(get(owner.(), url <> "/content?working_copy=true"), 200)

    assert modifier == c.current_actor.id

    assert %{"data" => %{"working_copies" => [%{"actor_id" => ^modifier}]}} =
             json_response(
               get(owner.(), url <> "/content?working_copy=true&actor_id=#{modifier}"),
               200
             )

    assert %{
             "data" => %{
               "working_copies" => [%{"id" => nil, "version" => 0, "title" => "Draft title"}]
             }
           } =
             json_response(get(owner.(), url <> "/content?working_copy=true&actor_id=me"), 200)

    assert %{"error" => "validation_error"} =
             json_response(
               get(owner.(), url <> "/content?working_copy=true&revision_id=#{head}"),
               422
             )

    assert %{
             "data" => [
               %{"id" => title, "operation" => "title"},
               %{"id" => diff, "operation" => "update"}
             ]
           } =
             json_response(get(owner.(), url <> "/proposals?actor_id=#{modifier}"), 200)

    assert {:ok, _} =
             call(FixtureServer, "document-create_annotation", %{
               "document_id" => id,
               "proposal_id" => diff,
               "body" => "Needs evidence",
               "side" => "after",
               "selection" => %{"start" => 0, "end" => 9, "quote" => "Candidate"}
             })

    assert %{"data" => [%{"proposal_id" => ^diff, "selected_text" => "Candidate"}]} =
             json_response(get(owner.(), url <> "/annotations"), 200)

    commit_entry = %{
      "document_id" => id,
      "scope" => "requirement",
      "scope_binding_id" => doc.scope_binding_id,
      "expected_requirement_id" => doc.requirement_id,
      "expected_mode" => "manual",
      "base_revision_id" => head,
      "proposal_ids" => [title]
    }

    assert %{
             "preview_match" => preview_match,
             "previews" => [%{"expected_selection" => expected_selection}]
           } =
             json_response(
               post(owner.(), "/api/v1/commits", %{
                 "action" => "preview",
                 "commits" => [commit_entry]
               }),
               200
             )

    assert %{
             "publications" => [
               %{
                 "current_revision_id" => next,
                 "accepted" => [^title]
               }
             ]
           } =
             json_response(
               post(owner.(), "/api/v1/commits", %{
                 "action" => "publish",
                 "preview_match" => preview_match,
                 "commits" => [Map.put(commit_entry, "expected_selection", expected_selection)]
               }),
               201
             )

    assert %{"data" => [%{"base_revision_id" => ^next, "after" => "Candidate text"}]} =
             json_response(get(owner.(), url <> "/proposals"), 200)

    assert %{
             "data" => %{
               "id" => ^diff,
               "after" => "Candidate text",
               "published_revision_id" => nil
             }
           } =
             json_response(get(owner.(), url <> "/proposals/#{diff}"), 200)
  end
end
