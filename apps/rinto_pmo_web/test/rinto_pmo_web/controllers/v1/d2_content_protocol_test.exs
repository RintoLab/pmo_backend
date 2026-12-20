defmodule RintoPMOWeb.V1.D2ContentProtocolTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers, only: [call: 3, refusal!: 1]

  alias RintoPMO.{Documents, DocumentsMock}
  alias RintoPMO.Documents.NativeDocuments
  alias RintoPMOWeb.MCP.FixtureServer

  test "both protocols refuse a packet lacking scope, and the granted tool writes an explicit direct revision",
       c do
    stub_with(DocumentsMock, Documents)
    body = "# Same title\n\nWide | table\n甲🙂  \n"

    {:ok, d} =
      NativeDocuments.create(c.human_actor, %{
        "scope" => "native",
        "title" => "Same title",
        "markdown" => body
      })

    url = "/api/v1/documents/#{d.id}/content"
    plain = %{"base_revision_id" => d.latest_revision.id, "title" => "Changed"}

    assert %{"error" => "intent_required"} =
             json_response(put(authenticate(build_conn()), url, plain), 422)

    refused = call(FixtureServer, "document-update_content", Map.put(plain, "document_id", d.id))
    assert refusal!(refused) =~ "intent_required"

    assert %{
             "data" => %{
               "scope" => "native",
               "scope_binding_id" => binding,
               "publish_mode" => "direct",
               "content_format" => "blocks_v2",
               "title" => "Same title",
               "markdown" => ^body,
               "blocks" => [%{"role" => "title"}, %{"role" => "body"}]
             }
           } =
             json_response(get(authenticate(build_conn()), url), 200)

    attrs =
      Map.merge(plain, %{
        "document_id" => d.id,
        "scope" => "native",
        "scope_binding_id" => binding,
        "intent" => "publish_now",
        "expected_mode" => "direct"
      })

    assert {:ok,
            %{
              outcome: :published,
              previous_revision_id: initial,
              revision: %{creator_id: creator}
            }} =
             call(FixtureServer, "document-update_content", attrs)

    assert initial == d.latest_revision.id and creator == c.current_actor.id

    assert %{"error" => "stale_document"} =
             json_response(
               put(authenticate(build_conn()), url, Map.delete(attrs, "document_id")),
               409
             )
  end
end
