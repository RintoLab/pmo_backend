defmodule RintoPMOWeb.V1.CommitControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  test "POST commits rejects legacy batch commit in favor of publication preview and confirm", %{
    conn: conn
  } do
    first = insert(:document)
    second = insert(:document)
    actor = insert(:actor)

    conn =
      post(conn, ~p"/api/v1/commits", %{
        "commits" => [
          %{
            "document_id" => first.id,
            "actor_id" => actor.id,
            "proposal_ids" => [UUIDv7.generate()]
          },
          %{
            "document_id" => second.id,
            "actor_id" => actor.id,
            "proposal_ids" => [UUIDv7.generate()]
          }
        ]
      })

    assert %{
             "error" => "validation_error",
             "details" => %{"action" => ["use publication preview and confirmation"]}
           } = json_response(conn, 422)
  end

  test "POST commits returns validation_error even for empty or malformed legacy payloads", %{
    conn: conn
  } do
    for body <- [%{"commits" => []}, %{}, %{"commits" => [%{"block_ids" => []}]}] do
      conn = post(conn, ~p"/api/v1/commits", body)

      assert %{
               "error" => "validation_error",
               "details" => %{"action" => ["use publication preview and confirmation"]}
             } = json_response(conn, 422)
    end
  end
end
