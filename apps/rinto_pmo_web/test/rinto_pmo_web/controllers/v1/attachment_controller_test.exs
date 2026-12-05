defmodule RintoPMOWeb.V1.AttachmentControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.AttachmentsMock
  alias RintoPMO.ImageFixtures

  describe "GET /attachments/:id" do
    test "returns metadata without the bytes", %{conn: conn} do
      attachment = insert(:attachment)

      expect(AttachmentsMock, :get_attachment!, fn _id -> attachment end)

      conn = get(conn, ~p"/api/v1/attachments/#{attachment.id}")
      data = json_response(conn, 200)["data"]

      assert data["mime_type"] == "image/png"
      refute Map.has_key?(data, "data")
    end
  end

  describe "GET /attachments/:id/content" do
    # The client uploaded the bytes but does not keep them: after a reload the
    # transcript has ids and still has to render the picture.
    test "serves the bytes inline for a browser to render", %{conn: conn} do
      attachment = insert(:attachment, filename: "chart.png")
      bytes = ImageFixtures.png()

      expect(AttachmentsMock, :get_attachment!, fn _id -> attachment end)
      expect(AttachmentsMock, :read_attachment, fn ^attachment -> {:ok, bytes} end)

      conn = get(conn, ~p"/api/v1/attachments/#{attachment.id}/content")

      assert response(conn, 200) == bytes
      assert get_resp_header(conn, "content-type") == ["image/png; charset=utf-8"]
      assert get_resp_header(conn, "content-disposition") == [~s(inline; filename="chart.png")]
    end

    test "never uses a direct upload's declaration for inline serving", %{conn: conn} do
      file =
        insert(:attachment, mime_type: "image/svg+xml", width: nil, height: nil, checksum: nil)

      expect(AttachmentsMock, :get_attachment!, fn _id -> file end)
      expect(AttachmentsMock, :read_attachment, fn ^file -> {:ok, "<svg/>"} end)

      conn = get(conn, ~p"/api/v1/attachments/#{file.id}/content")
      assert response(conn, 200) == "<svg/>"
      assert get_resp_header(conn, "content-disposition") == ["attachment"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(conn, "content-type") == ["application/octet-stream; charset=utf-8"]
    end

    test "reports missing bytes as a server error, not an empty image", %{conn: conn} do
      attachment = insert(:attachment)

      expect(AttachmentsMock, :get_attachment!, fn _id -> attachment end)

      expect(AttachmentsMock, :read_attachment, fn _attachment ->
        {:error, :attachment_unreadable, %{"reason" => "enoent"}}
      end)

      conn = get(conn, ~p"/api/v1/attachments/#{attachment.id}/content")

      assert json_response(conn, 500)["error"] == "attachment_unreadable"
    end
  end

  describe "DELETE /attachments/:id" do
    test "removes the attachment", %{conn: conn} do
      attachment = insert(:attachment)

      expect(AttachmentsMock, :get_attachment!, fn _id -> attachment end)
      expect(AttachmentsMock, :delete_attachment, fn ^attachment -> {:ok, attachment} end)

      conn = delete(conn, ~p"/api/v1/attachments/#{attachment.id}")

      assert response(conn, 204) == ""
    end

    test "reports a storage deletion failure with its own retryable error", %{conn: conn} do
      attachment = insert(:attachment)

      expect(AttachmentsMock, :get_attachment!, fn _id -> attachment end)

      expect(AttachmentsMock, :delete_attachment, fn ^attachment ->
        {:error, :attachment_undeletable, %{"reason" => "storage_failed"}}
      end)

      conn = delete(conn, ~p"/api/v1/attachments/#{attachment.id}")

      assert %{
               "error" => "attachment_undeletable",
               "message" => message,
               "details" => %{"reason" => "storage_failed"}
             } = json_response(conn, 503)

      assert message =~ "Retry when storage is available"
    end
  end
end
