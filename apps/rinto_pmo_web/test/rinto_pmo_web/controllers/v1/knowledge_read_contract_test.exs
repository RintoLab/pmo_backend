defmodule RintoPMOWeb.V1.KnowledgeReadContractTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Knowledge.{Facts, Habits}
  alias RintoPMO.LegacyKnowledgeFixture

  setup do
    %{audit: %{actor_id: insert(:multica_agent).id, channel: "mcp"}}
  end

  test "Habit effective views exclude pending and rejected content; explicit history retains both",
       %{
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
      "revision_id" => approved,
      "content_source" => "dedicated",
      "type" => "habit"
    }

    assert %{"records" => [row]} = library("tab=habit&confirmed=true")
    assert Map.take(row, Map.keys(summary)) == summary
    refute Map.has_key?(row, "revisions")
    assert %{"records" => []} = library("tab=habit&confirmed=false")

    assert %{"detail" => detail} = library("tab=habit&id=#{id}")
    assert Map.take(detail, Map.keys(summary)) == summary

    pending = propose_habit(id, approved, "C pending", audit)
    assert %{"detail" => ^detail} = library("tab=habit&id=#{id}")
    refute Map.has_key?(detail, "pending_revision_id")
    refute Map.has_key?(detail, "revisions")

    path = "/api/v1/habits/#{id}/revisions"

    assert %{
             "revisions" => [
               %{"revision_id" => ^pending, "classification" => "current_pending"},
               %{"revision_id" => ^candidate, "classification" => "rejected"},
               %{"revision_id" => ^approved, "classification" => "current_confirmed"}
             ]
           } = data(path)

    assert %{
             "blocks" => [_, %{"role" => "body", "content" => "A approved"}],
             "content_seq" => 1
           } = data(path <> "/#{approved}")

    assert %{
             "blocks" => [_, %{"role" => "body", "content" => "B rejected"}],
             "content_seq" => 2,
             "classification" => "rejected"
           } =
             data(path <> "/#{candidate}")

    assert %{
             "blocks" => [_, %{"role" => "body", "content" => "C pending"}],
             "classification" => "current_pending"
           } =
             data(path <> "/#{pending}")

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

  test "Habit management lists live pending; never-approved entries require explicit reads",
       %{
         audit: audit
       } do
    {rejected_id, rejected} = habit("Only rejected", audit)
    {pending_id, first} = habit("Old rejected", audit)
    assert {:ok, _} = Habits.reject(%{id: rejected_id, revision_id: rejected}, audit)
    assert {:ok, _} = Habits.reject(%{id: pending_id, revision_id: first}, audit)
    pending = propose_habit(pending_id, nil, "Pending resubmission", audit)

    assert %{"records" => []} = library("tab=habit")

    assert %{
             "records" => [
               %{"id" => ^pending_id, "pending_revision_id" => ^pending, "content_seq" => 2}
             ]
           } =
             library("tab=habit&projection=management")

    assert %{
             "blocks" => [_, %{"role" => "body", "content" => "Only rejected"}],
             "classification" => "rejected",
             "content_seq" => 1
           } =
             data("/api/v1/habits/#{rejected_id}/revisions/#{rejected}")

    assert %{
             "blocks" => [_, %{"role" => "body", "content" => "Pending resubmission"}],
             "classification" => "current_pending"
           } =
             data("/api/v1/habits/#{pending_id}/revisions/#{pending}")

    assert %{
             "blocks" => [_, %{"role" => "body", "content" => "Old rejected"}],
             "classification" => "rejected"
           } =
             data("/api/v1/habits/#{pending_id}/revisions/#{first}")
  end

  test "a rejected Fact is absent from effective views but remains visible in explicit history",
       %{audit: audit} do
    assert {:ok, %{"fact_id" => id, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "Only rejected", statement: "B", request_id: "fact"},
               audit
             )

    assert {:ok, _} = Facts.reject(%{id: id, revision_id: revision}, audit)
    assert %{"records" => []} = library("tab=fact")

    assert %{
             "current_revision_id" => nil,
             "pending_revision_id" => nil,
             "revisions" => [%{"revision_id" => ^revision, "classification" => "rejected"}]
           } =
             data("/api/v1/facts/#{id}/revisions")

    assert %{
             "blocks" => [_, %{"role" => "body", "content" => "B"}],
             "classification" => "rejected"
           } =
             data("/api/v1/facts/#{id}/revisions/#{revision}")
  end

  test "updated lists order before paging and filter pending Facts", %{audit: audit} do
    [first, second] =
      for name <- ["alpha", "beta"] do
        {:ok, %{"fact_id" => id}} =
          LegacyKnowledgeFixture.register(
            Facts,
            %{subject: name, statement: name, request_id: name},
            audit
          )

        id
      end

    query = "tab=fact&sort=revision_desc&limit=1"
    assert %{"total" => 2, "records" => [%{"id" => ^second, "updated_at" => at}]} = library(query)
    assert is_binary(at)
    assert %{"total" => 2, "records" => []} = library(query <> "&offset=2")
    assert %{"total" => 2, "records" => [%{"id" => ^first}]} = library(query <> "&offset=1")
    assert %{"total" => 0} = library(query <> "&confirmed=true")
    assert %{"total" => 2} = library(query <> "&confirmed=false")
    {id, rev} = habit("test", audit)
    assert %{"records" => []} = library("tab=habit&sort=revision_desc")

    assert {:ok, _} =
             Habits.confirm(%{id: id, revision_id: rev, expected_current_revision_id: nil}, audit)

    assert %{"records" => [%{"id" => ^id, "pending_revision_id" => nil}]} =
             library("tab=habit&sort=revision_desc")
  end

  defp data(path), do: (authenticate(build_conn()) |> get(path) |> json_response(200))["data"]

  defp library(query) do
    authenticate(build_conn())
    |> get("/api/v1/knowledge-library?#{query}")
    |> json_response(200)
  end

  defp habit(statement, audit) do
    assert {:ok, %{"habit_id" => id, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               Habits,
               %{statement: statement, request_id: statement},
               audit
             )

    {id, revision}
  end

  defp propose_habit(id, base, statement, audit) do
    assert {:ok, %{"revision_id" => revision}} =
             LegacyKnowledgeFixture.propose(
               Habits,
               %{id: id, base_revision_id: base, statement: statement, request_id: statement},
               audit
             )

    revision
  end
end
