defmodule RintoPMOWeb.V1.WorkingCopyControllerTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers, only: [call: 3, refusal!: 1]

  alias RintoPMO.{Annotations, AnnotationsMock, Documents, DocumentsMock}
  alias RintoPMOWeb.MCP.FixtureServer

  test "an MCP working copy and thread are reviewed and published over owner REST", c do
    stub_with(DocumentsMock, Documents)
    stub_with(AnnotationsMock, Annotations)
    project = insert(:project)

    {:ok, doc} =
      Documents.create_document(%{
        title: "Guide",
        markdown: "Original",
        project_id: project.id,
        actor_id: c.human_actor.id
      })

    id = doc.id
    doc = Documents.get_document!(id)
    base = doc.latest_revision.id
    [block] = doc.latest_revision.blocks
    args = %{"document_id" => id, "base_revision_id" => base}
    edit = %{"op" => "update", "block_id" => block.block_id, "content" => "Draft published"}

    assert {:ok, draft} =
             call(FixtureServer, "doc_publish_draft", Map.put(args, "block_ops", [edit]))

    assert draft.parent_id == base
    assert [%{actor_id: actor}] = draft.blocks
    assert actor == c.current_actor.id
    assert refusal!(call(FixtureServer, "doc_publish_draft", args)) =~ "409 (stale_document)"

    {:ok, _} = Documents.formalize_document(doc)
    base = draft.id
    copy_args = %{"document_id" => id, "base_revision_id" => base, "version" => 0}
    formal_edit = %{edit | "content" => "Formal candidate"}

    assert {:ok, %{"version" => 0}} =
             call(FixtureServer, "doc_working_copy", %{"document_id" => id})

    assert {:ok, %{"version" => 1}} =
             call(
               FixtureServer,
               "doc_save_working_copy",
               Map.put(copy_args, "block_ops", [formal_edit])
             )

    assert refusal!(
             call(FixtureServer, "doc_publish_draft", Map.put(args, "base_revision_id", base))
           ) =~
             "409 (working_copy_required)"

    owner = fn -> authenticate(build_conn()) end
    url = "/api/v1/documents/#{id}"

    assert %{"data" => [%{"id" => proposal}], "meta" => %{"current_revision_id" => ^base}} =
             json_response(get(owner.(), url <> "/working-changes"), 200)

    assert {:ok, _} =
             call(FixtureServer, "doc_annotate", %{
               "document_id" => id,
               "proposal_id" => proposal,
               "body" => "Needs evidence",
               "side" => "after",
               "selection" => %{"start" => 0, "end" => 6}
             })

    assert %{
             "data" => [
               %{"id" => thread, "proposal_id" => ^proposal, "selected_text" => "Formal"}
             ]
           } =
             json_response(get(owner.(), url <> "/annotations"), 200)

    assert %{
             "data" => %{"parent_id" => ^base},
             "meta" => %{"accepted_proposal_ids" => [^proposal]}
           } =
             json_response(
               post(owner.(), url <> "/working-changes/commit", %{
                 "base_revision_id" => base,
                 "proposal_ids" => [proposal],
                 "confirm_annotation_ids" => [thread]
               }),
               201
             )

    assert %{"data" => %{"id" => ^proposal, "after" => "Formal candidate"}} =
             json_response(get(owner.(), url <> "/proposals/#{proposal}"), 200)

    assert %{"data" => %{"proposal_id" => ^proposal, "confirmed_at" => confirmed_at}} =
             json_response(get(owner.(), url <> "/annotations/#{thread}"), 200)

    assert is_binary(confirmed_at)

    assert {:ok, %{revisions: [_, _, _]}} =
             call(FixtureServer, "doc_revisions", %{"document_id" => id})
  end
end
