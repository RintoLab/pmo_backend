defmodule RintoPMOWeb.V1.HabitRevisionApprovalTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Knowledge.{Facts, HabitManagement, Habits}
  alias RintoPMO.LegacyKnowledgeFixture

  setup do
    author = insert(:multica_agent)
    audit = %{actor_id: author.id, channel: "mcp"}

    assert {:ok, %{"habit_id" => id}} =
             LegacyKnowledgeFixture.register(
               HabitManagement,
               %{
                 body: "Write the user-facing change first.",
                 reference: "Record-level writing guide",
                 request_id: "register",
                 source: nil
               },
               audit
             )

    assert {:ok, %{pending_revision_id: first}} = HabitManagement.show(id)
    %{audit: audit, id: id, first: first}
  end

  test "reads exact snapshots and confirms or rejects only the live candidate", %{
    conn: conn,
    audit: audit,
    id: id,
    first: first
  } do
    initial = "/api/v1/habits/#{id}/revisions/#{first}"

    assert %{"error" => "unauthorized"} =
             get(build_conn(), initial <> "/approval") |> json_response(401)

    assert %{"error" => "unauthorized"} =
             post(build_conn(), initial <> "/reject", %{}) |> json_response(401)

    assert %{
             "base_revision_id" => nil,
             "current_revision_id" => nil,
             "pending_revision_id" => ^first,
             "classification" => "current_pending",
             "reviewable" => true,
             "subject" => "",
             "body" => "Write the user-facing change first."
           } = read(conn, initial)

    assert %{"error" => "validation_error"} = decide(conn, initial, "confirm", %{}, 422)

    assert %{"status" => "confirmed"} =
             decide(conn, initial, "confirm", %{expected_current_revision_id: nil}, 200)

    replaced = propose(id, first, %{evidence: "Earlier evidence"}, "earlier", audit)

    candidate =
      propose(
        id,
        first,
        %{evidence: "New evidence", applies_to: "Desktop", subject: "Release notes"},
        "current",
        audit
      )

    old = "/api/v1/habits/#{id}/revisions/#{replaced}"
    target = "/api/v1/habits/#{id}/revisions/#{candidate}"

    assert %{
             "classification" => "superseded",
             "reviewable" => false,
             "body" => "Write the user-facing change first.\n\nEarlier evidence"
           } = read(conn, old)

    first_view = read(conn, initial)

    assert %{"classification" => "current_confirmed", "evidence" => nil, "applies_to" => nil} =
             first_view

    selected = read(conn, target)

    assert %{
             "habit_id" => ^id,
             "revision_id" => ^candidate,
             "base_revision_id" => ^first,
             "current_revision_id" => ^first,
             "pending_revision_id" => ^candidate,
             "classification" => "current_pending",
             "reviewable" => true,
             "subject" => "Release notes",
             "body" => "Write the user-facing change first.\n\nDesktop\n\nNew evidence",
             "snapshot_backfilled" => false
           } = selected

    refute Map.has_key?(selected, "reference")
    refute Map.has_key?(selected, "statement")

    assert %{
             "detail" =>
               %{"revision_id" => ^first, "reference" => "Record-level writing guide"} = effective
           } =
             conn |> get("/api/v1/knowledge-library?tab=habit&id=#{id}") |> json_response(200)

    refute Map.has_key?(effective, "pending_revision_id")
    refute Map.has_key?(effective, "revisions")

    assert %{
             "data" => %{
               "current_revision_id" => ^first,
               "pending_revision_id" => ^candidate,
               "revisions" => [latest | _] = revisions
             }
           } =
             conn |> get("/api/v1/habits/#{id}/revisions") |> json_response(200)

    assert latest["revision_id"] == candidate
    refute Enum.any?(revisions, &Map.has_key?(&1, "reference"))

    assert %{"data" => snapshot} = conn |> get(target) |> json_response(200)
    assert [_, %{"role" => "body"} | _] = snapshot["blocks"]

    body_text =
      snapshot["blocks"] |> Enum.filter(&(&1["role"] == "body")) |> Enum.map_join(& &1["content"])

    assert body_text == selected["body"]

    for {path, action, body} <- [
          {old, "confirm", %{expected_current_revision_id: first}},
          {old, "reject", %{}},
          {target, "confirm", %{expected_current_revision_id: nil}}
        ] do
      assert %{
               "error" => "habit_revision_conflict",
               "details" => details
             } = decide(conn, path, action, body, 409)

      assert details == %{}

      assert %{"current_revision_id" => ^first, "pending_revision_id" => ^candidate} =
               read(conn, target)
    end

    assert decide(conn, target, "reject", %{}, 200) ==
             %{"habit_id" => id, "revision_id" => candidate, "status" => "rejected"}

    assert decide(conn, target, "reject", %{}, 200) ==
             %{"habit_id" => id, "revision_id" => candidate, "status" => "already_processed"}

    assert %{
             "classification" => "rejected",
             "current_revision_id" => ^first,
             "pending_revision_id" => nil,
             "reviewable" => false
           } = read(conn, target)

    next =
      propose(id, first, %{statement: "Start with the change users will notice."}, "new", audit)

    next_path = "/api/v1/habits/#{id}/revisions/#{next}"

    assert decide(conn, next_path, "confirm", %{expected_current_revision_id: first}, 200) ==
             %{"habit_id" => id, "revision_id" => next, "status" => "confirmed"}

    assert %{"current_revision_id" => ^next, "pending_revision_id" => nil} = read(conn, next_path)

    assert %{"classification" => "historical_confirmed", "reviewable" => false} =
             read(conn, initial)
  end

  test "typed ownership, path integrity, and archive protection preserve the old confirmation replay",
       %{
         conn: conn,
         audit: audit,
         id: id,
         first: first
       } do
    assert {:ok, %{"fact_id" => fact, "pending_revision_id" => fact_revision}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "Fact", statement: "Statement", request_id: "fact"},
               audit
             )

    target = "/api/v1/habits/#{id}/revisions/#{first}"

    assert %{"error" => "not_found"} =
             conn
             |> get("/api/v1/habits/#{fact}/revisions/#{fact_revision}/approval")
             |> json_response(404)

    assert %{"error" => "not_found"} =
             decide(conn, "/api/v1/habits/#{id}/revisions/#{fact_revision}", "reject", %{}, 404)

    assert %{"error" => "validation_error"} =
             decide(
               conn,
               target,
               "confirm",
               %{revision_id: fact_revision, expected_current_revision_id: nil},
               422
             )

    assert %{"status" => "confirmed"} =
             decide(conn, "/api/v1/habits/#{id}", "confirm", %{expected_content_seq: 1}, 200)

    assert {:ok, _} = Habits.archive(%{ids: [id]}, audit)

    assert %{"status" => "already_confirmed", "archived" => true} =
             decide(conn, "/api/v1/habits/#{id}", "confirm", %{expected_content_seq: 1}, 200)

    assert decide(conn, target, "confirm", %{expected_current_revision_id: nil}, 200) ==
             %{"habit_id" => id, "revision_id" => first, "status" => "already_processed"}

    assert %{"error" => "habit_archived"} = decide(conn, target, "reject", %{}, 409)

    assert {:ok, %{"habit_id" => new_id, "pending_revision_id" => pending}} =
             LegacyKnowledgeFixture.register(
               Habits,
               %{statement: "Never confirmed", request_id: "other"},
               audit
             )

    assert {:ok, _} = Habits.archive(%{ids: [new_id]}, audit)
    archived = "/api/v1/habits/#{new_id}/revisions/#{pending}"

    assert %{"error" => "habit_archived"} =
             decide(conn, archived, "confirm", %{expected_current_revision_id: nil}, 409)

    assert %{"error" => "habit_archived"} = decide(conn, archived, "reject", %{}, 409)

    assert %{"reviewable" => false, "pending_revision_id" => nil, "archived_at" => time} =
             read(conn, archived)

    assert is_binary(time)
  end

  defp propose(id, base, content, key, audit) do
    assert {:ok, %{"revision_id" => revision}} =
             LegacyKnowledgeFixture.propose(
               Habits,
               Map.merge(%{id: id, base_revision_id: base, request_id: key}, content),
               audit
             )

    revision
  end

  defp read(conn, path), do: conn |> get(path <> "/approval") |> json_response(200)

  defp decide(conn, path, op, params, code),
    do: conn |> post(path <> "/" <> op, params) |> json_response(code)
end
