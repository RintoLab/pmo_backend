defmodule RintoPMOWeb.V1.KnowledgeReadContractTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Knowledge.{Facts, Habits}

  setup do
    %{audit: %{actor_id: insert(:multica_agent).id, channel: "mcp"}}
  end

  test "Habit REST lists and shows the formal summary without hiding rejected revisions", %{
    audit: audit
  } do
    {id, approved} = habit("A approved", audit)

    assert {:ok, _} =
             Habits.confirm(
               %{id: id, revision_id: approved, expected_current_revision_id: nil},
               audit
             )

    candidate = propose_habit(id, approved, "B rejected", audit)
    assert {:ok, _} = Habits.reject(%{id: id, revision_id: candidate}, audit)

    summary = %{
      "id" => id,
      "content_seq" => 1,
      "body" => "A approved",
      "status" => "confirmed",
      "classification" => "current_confirmed",
      "confirmed" => true
    }

    assert %{"records" => [row]} = library("tab=habit&confirmed=true")
    assert Map.take(row, Map.keys(summary)) == summary
    refute Map.has_key?(row, "revisions")
    assert %{"records" => []} = library("tab=habit&confirmed=false")

    assert %{"detail" => detail} = library("tab=habit&id=#{id}")
    assert Map.take(detail, Map.keys(summary)) == summary

    assert [
             %{
               "revision_id" => ^candidate,
               "content_seq" => 2,
               "body" => "B rejected",
               "status" => "rejected"
             },
             %{
               "revision_id" => ^approved,
               "content_seq" => 1,
               "body" => "A approved",
               "classification" => "current_confirmed"
             }
           ] = detail["revisions"]

    pending = propose_habit(id, approved, "C pending", audit)

    assert %{
             "detail" => %{
               "body" => "A approved",
               "content_seq" => 1,
               "revisions" => [
                 %{
                   "revision_id" => ^pending,
                   "body" => "C pending",
                   "classification" => "current_pending"
                 },
                 %{"revision_id" => ^candidate, "classification" => "rejected"},
                 %{"revision_id" => ^approved, "classification" => "current_confirmed"}
               ]
             }
           } = library("tab=habit&id=#{id}")

    assert %{"error" => "knowledge_content_conflict", "details" => details} =
             authenticate(build_conn())
             |> post("/api/v1/habits/#{id}/confirm", %{expected_content_seq: 1})
             |> json_response(409)

    assert details == %{}

    replay =
      authenticate(build_conn())
      |> post("/api/v1/habits/#{id}/revisions/#{approved}/confirm", %{
        expected_current_revision_id: nil
      })
      |> json_response(200)

    assert replay == %{
             "habit_id" => id,
             "revision_id" => approved,
             "status" => "already_processed"
           }
  end

  test "Habit REST includes never-approved entries and chooses pending before the rejected fallback",
       %{
         audit: audit
       } do
    {rejected_id, rejected} = habit("Only rejected", audit)
    {pending_id, first} = habit("Old rejected", audit)
    assert {:ok, _} = Habits.reject(%{id: rejected_id, revision_id: rejected}, audit)
    assert {:ok, _} = Habits.reject(%{id: pending_id, revision_id: first}, audit)
    pending = propose_habit(pending_id, nil, "Pending resubmission", audit)

    assert %{"records" => records} = library("tab=habit")

    assert %{
             ^rejected_id => %{
               "content_seq" => 1,
               "body" => "Only rejected",
               "status" => "rejected",
               "confirmed" => false
             },
             ^pending_id => %{
               "content_seq" => 2,
               "body" => "Pending resubmission",
               "status" => "pending",
               "confirmed" => false
             }
           } = Map.new(records, &{&1["id"], &1})

    assert %{
             "detail" => %{
               "confirmed" => false,
               "status" => "rejected",
               "body" => "Only rejected",
               "revisions" => [
                 %{"revision_id" => ^rejected, "classification" => "rejected"}
               ]
             }
           } = library("tab=habit&id=#{rejected_id}")

    assert %{
             "detail" => %{
               "body" => "Pending resubmission",
               "revisions" => [
                 %{"revision_id" => ^pending, "classification" => "current_pending"},
                 %{"revision_id" => ^first, "classification" => "rejected"}
               ]
             }
           } = library("tab=habit&id=#{pending_id}")
  end

  test "Fact REST still defaults to all entries and all revisions in detail", %{audit: audit} do
    assert {:ok, %{"fact_id" => id, "pending_revision_id" => revision}} =
             Facts.register(
               %{subject: "Only rejected", statement: "B", request_id: "fact"},
               audit
             )

    assert {:ok, _} = Facts.reject(%{id: id, revision_id: revision}, audit)
    assert %{"records" => [%{"id" => ^id}]} = library("tab=fact")

    assert %{
             "detail" => %{
               "current" => nil,
               "pending" => [],
               "history" => [
                 %{"id" => ^revision, "statement" => "B", "state" => "rejected"}
               ]
             }
           } = library("tab=fact&id=#{id}")
  end

  defp library(query) do
    authenticate(build_conn())
    |> get("/api/v1/knowledge-library?#{query}")
    |> json_response(200)
  end

  defp habit(statement, audit) do
    assert {:ok, %{"habit_id" => id, "pending_revision_id" => revision}} =
             Habits.register(%{statement: statement, request_id: statement}, audit)

    {id, revision}
  end

  defp propose_habit(id, base, statement, audit) do
    assert {:ok, %{"revision_id" => revision}} =
             Habits.propose(
               %{id: id, base_revision_id: base, statement: statement, request_id: statement},
               audit
             )

    revision
  end
end
