defmodule RintoPMOWeb.V1.CaseControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.Knowledge.Habits

  test "deletion impact preserves each Habit ID across pages and mark states", %{conn: conn} do
    id = register_case(conn)
    path = "/api/v1/cases/#{id}"
    agent = insert(:multica_agent)
    audit = %{actor_id: agent.id, channel: "mcp"}

    {untitled, revision} = create_habit(audit, "", 0)

    assert {:ok, _} =
             Habits.confirm(
               %{id: untitled, revision_id: revision, expected_current_revision_id: nil},
               audit
             )

    same_subject_ids = for i <- 1..20, do: elem(create_habit(audit, "Same title", i), 0)
    {pending_untitled, _} = create_habit(audit, "", 21)
    expected = Enum.sort([untitled, pending_untitled | same_subject_ids])

    for habit_id <- expected do
      assert %{"changed" => true} =
               conn |> put(path <> "/habits/#{habit_id}") |> json_response(200)
    end

    version = assert_habit_impact(conn, path, false, expected, untitled, pending_untitled)

    assert %{"changed" => true} =
             conn
             |> put_req_header("idempotency-key", UUIDv7.generate())
             |> put(path <> "/pending-delete")
             |> json_response(200)

    refute assert_habit_impact(conn, path, true, expected, untitled, pending_untitled) == version
  end

  test "current editing scope and exact historical revisions cannot be mixed", %{conn: conn} do
    %{"id" => id, "revision_id" => first} = register_case_receipt(conn)
    current = "/api/v1/cases/#{id}"
    historical = current <> "/revisions/#{first}"

    assert %{"revision_id" => head} =
             conn
             |> patch(current, %{base_revision_id: first, title: "Updated case"})
             |> json_response(200)

    refute head == first

    assert %{"revision_id" => ^head, "blocks" => [%{"content" => "Case text."}]} =
             conn |> get(current <> "?scope=content") |> json_response(200)

    assert %{"revision_id" => ^first, "title" => "Case"} =
             conn |> get(historical) |> json_response(200)

    for invalid <- [
          historical <> "?scope=content",
          historical <> "?scope=content&scope=content",
          historical <> "?scope=future",
          current <> "?scope=content&revision_id=#{first}",
          current <> "?scope=content&scope=content",
          current <> "?scope=future",
          current <> "/revisions?scope=content"
        ] do
      assert %{"error" => "validation_error"} = conn |> get(invalid) |> json_response(422)
    end
  end

  defp create_habit(audit, subject, index) do
    attrs = %{statement: "Synthetic habit #{index}", request_id: UUIDv7.generate()}
    attrs = if subject == "", do: attrs, else: Map.put(attrs, :subject, subject)

    assert {:ok, %{"habit_id" => id, "pending_revision_id" => revision}} =
             Habits.register(attrs, audit)

    {id, revision}
  end

  defp assert_habit_impact(conn, path, marked?, expected, confirmed, pending) do
    endpoint = path <> "/deletion-impact"

    assert %{
             "id" => id,
             "pending_delete" => ^marked?,
             "impact_version" => version,
             "counts" => %{"habits" => 22},
             "groups" => %{"habits" => %{"items" => first, "next_cursor" => cursor}}
           } = conn |> get(endpoint) |> json_response(200)

    query = URI.encode_query(%{group: "habits", expected_impact: version, cursor: cursor})

    assert %{
             "id" => ^id,
             "group" => "habits",
             "impact_version" => ^version,
             "items" => last,
             "next_cursor" => nil
           } = conn |> get(endpoint <> "?" <> query) |> json_response(200)

    assert length(first) == 20
    assert length(last) == 2
    all = first ++ last
    assert Enum.map(all, & &1["id"]) == expected

    assert %{"id" => ^confirmed, "subject" => nil, "status" => "confirmed"} =
             Enum.find(all, &(&1["id"] == confirmed))

    assert %{"id" => ^pending, "subject" => nil, "status" => "pending"} =
             Enum.find(all, &(&1["id"] == pending))

    assert Enum.count(all, &(&1["subject"] == "Same title")) == 20
    version
  end

  defp register_case(conn), do: register_case_receipt(conn)["id"]

  defp register_case_receipt(conn) do
    conn
    |> post("/api/v1/cases", %{
      request_id: UUIDv7.generate(),
      title: "Case",
      markdown: "Case text."
    })
    |> json_response(201)
  end
end
