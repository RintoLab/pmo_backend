defmodule RintoPMOWeb.MCP.AttachmentToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMOWeb.MCP.AttachmentTools
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  test "defines exactly two attachment tools before any publication or credential filtering" do
    names = AttachmentTools.tools() |> Enum.map(& &1.name) |> Enum.sort()
    assert names == ~w(attachment-get_download_url attachment-prepare_upload)
  end

  test "the new download tool signs the unchanged durable URI of a historical image" do
    %{id: id} = insert(:attachment, mime_type: "image/png")

    assert {:ok, %{url: url, expires_in: 300}} =
             call(All, "attachment-get_download_url", %{"uri" => "rinto://attachment/#{id}"})

    assert %URI{
             scheme: "https",
             host: "download.example.test",
             path: "/test-bucket/attachments/" <> ^id,
             query: query
           } = URI.parse(url)

    assert %{
             "X-Amz-Expires" => "300",
             "X-Amz-Signature" => signature,
             "response-cache-control" => "private, no-store",
             "response-content-disposition" => "attachment",
             "response-content-type" => "image/png"
           } = URI.decode_query(query)

    assert signature =~ ~r/\A[0-9a-f]{64}\z/
  end

  test "does not sign a dedicated attachment without a business location" do
    %{id: id} = insert(:attachment, is_dedicated: true)

    assert refusal!(
             call(All, "attachment-get_download_url", %{"uri" => "rinto://attachment/#{id}"})
           ) =~ "(not_found)"
  end

  test "only accepts attachment reference URIs and refuses to sign for a missing row" do
    id = UUIDv7.generate()

    for uri <- ["https://example.test/#{id}", "rinto://doc/#{id}", "rinto://attachment/nope"] do
      assert refusal!(call(All, "attachment-get_download_url", %{"uri" => uri})) =~
               "(bad_request)"
    end

    assert refusal!(
             call(All, "attachment-get_download_url", %{"uri" => "rinto://attachment/#{id}"})
           ) =~ "(not_found)"
  end
end
