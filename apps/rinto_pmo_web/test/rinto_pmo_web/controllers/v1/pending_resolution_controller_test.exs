defmodule RintoPMOWeb.V1.PendingResolutionControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.{Documents, PendingResolutionFixture}

  setup c do
    stub_with(RintoPMO.DocumentsMock, Documents)
    {:ok, pending: PendingResolutionFixture.seed(c.current_actor, insert(:multica_agent))}
  end

  test "native review gets actor, source and carrier separately; lock 409 targets the actual item",
       c do
    p = c.pending
    path = "/documents/#{p.doc.id}"
    id = p.p
    source = p.source.id
    copy = p.blocker.working_copy_id

    assert %{
             "data" => %{
               "action_permissions" => %{
                 "read_resolution_history" => "all",
                 "save_own_pending_with_receipt" => true
               }
             }
           } = get_json(path <> "/content")

    assert %{
             "data" => %{
               "working_copies" => [
                 %{"id" => ^copy, "pending" => [%{"id" => ^id, "source_copy_id" => ^source}]}
               ]
             }
           } = get_json(path <> "/content?working_copy=true")

    assert %{"data" => %{"working_copies" => [%{"id" => nil, "pending" => []}]}} =
             get_json(path <> "/content?working_copy=true&actor_id=me")

    lock =
      Map.merge(PendingResolutionFixture.scope(p.doc), %{
        "expected_locked" => true,
        "locked" => false
      })

    assert %{
             "error" => "unpublished_changes",
             "message" => "存在未提交的修改，请先提交修改",
             "details" => %{
               "proposal_count" => 0,
               "pending_count" => 1,
               "blockers" => [%{"pending_ids" => [^id]}]
             }
           } = put_json(path <> "/publish-lock", lock, 409)

    input = PendingResolutionFixture.command(p, "discard")
    endpoint = path <> "/pending/#{id}/resolve"

    assert %{
             "data" => %{
               "preview_match" => matching,
               "effect" => %{"operation" => "drop_pending", "pending_id" => ^id}
             }
           } = post_json(endpoint, input, 200)

    confirm = Map.merge(input, %{"action" => "confirm", "preview_match" => matching})

    assert %{"error" => "validation_error"} =
             post_json(endpoint, Map.put(confirm, "pending_id", UUIDv7.generate()), 422)

    assert %{
             "data" => %{
               "locked" => true,
               "resolution" => %{"outcome" => "discarded", "pending_id" => ^id}
             }
           } = post_json(endpoint, confirm, 200)

    assert %{"data" => %{"locked" => false}} = put_json(path <> "/publish-lock", lock, 200)

    assert %{
             "data" => [%{"source" => %{"after" => "期限 14 天\n"}}],
             "meta" => %{"next_cursor" => nil}
           } = get_json(path <> "/pending-resolutions?pending_id=#{id}")
  end

  test "actual merge response has 201 and a new stable block ID", c do
    p = c.pending

    input =
      PendingResolutionFixture.command(
        p,
        "merge_publish",
        PendingResolutionFixture.insert("merged")
      )

    path = "/documents/#{p.doc.id}/pending/#{p.p}/resolve"

    assert %{"data" => %{"preview_match" => match, "effect" => %{"operation" => "insert_block"}}} =
             post_json(path, input, 200)

    expected = p.doc.latest_revision.id

    assert %{
             "data" => %{
               "previous_revision_id" => ^expected,
               "current_revision_id" => new_id,
               "inserted_block_ids" => %{"replacement" => block},
               "resolution" => %{
                 "outcome" => "merged_published",
                 "result" => %{"block_id" => block}
               }
             }
           } =
             post_json(
               path,
               Map.merge(input, %{"action" => "confirm", "preview_match" => match}),
               201
             )

    assert Enum.any?(
             PendingResolutionFixture.read_head(new_id).blocks,
             &(&1.block_id == block and &1.content == "merged")
           )
  end

  defp get_json(path),
    do: authenticate(build_conn()) |> get("/api/v1" <> path) |> json_response(200)

  defp put_json(path, attrs, status),
    do: authenticate(build_conn()) |> put("/api/v1" <> path, attrs) |> json_response(status)

  defp post_json(path, attrs, status),
    do: authenticate(build_conn()) |> post("/api/v1" <> path, attrs) |> json_response(status)
end
