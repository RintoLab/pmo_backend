defmodule RintoPMOWeb.V1.KnowledgeLibrarySkillFilterTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Knowledge.{Habits, Labels, Skills}
  alias RintoPMO.LegacyKnowledgeFixture

  setup do
    audit = %{actor_id: insert(:multica_agent).id, channel: "mcp"}

    assert {:ok, %{"habit_id" => habit_id, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               Habits,
               %{statement: "Source habit", request_id: "source"},
               audit
             )

    assert {:ok, _} =
             Habits.confirm(
               %{id: habit_id, revision_id: revision, expected_current_revision_id: nil},
               audit
             )

    {:ok, %{id: a}} = RintoPMO.PropertyFixture.label("topic", "A")
    assert {:ok, %{id: ^a}} = Labels.bind(:habit, habit_id, {:id, a}, audit)
    assert {:ok, %{id: b}} = RintoPMO.PropertyFixture.label("topic", "B")

    sources = [%{habit_id: habit_id, content_seq: 1, fully_covered: true}]
    a_only = submit_skill("A only", [], audit)
    b_only = submit_skill("B on skill, A on source", sources, audit)
    both = submit_skill("A and B", [], audit)
    source_only = submit_skill("A on source only", sources, audit)

    assert {:ok, _} = Labels.bind(:skill, a_only, {:id, a}, audit)
    assert {:ok, _} = Labels.bind(:skill, b_only, {:id, b}, audit)
    assert {:ok, _} = Labels.bind(:skill, both, {:id, a}, audit)
    assert {:ok, _} = Labels.bind(:skill, both, {:id, b}, audit)
    assert {:ok, _} = Skills.confirm(%{id: both, expected_content_seq: 1}, audit)

    %{a: a, b: b, a_only: a_only, b_only: b_only, both: both, source_only: source_only}
  end

  test "ANY and ALL only match direct skill bindings, including for pending skills", data do
    %{a: a, b: b, a_only: a_only, b_only: b_only, both: both, source_only: source_only} = data
    selected = "#{a},#{b}"
    union = Enum.sort([a_only, b_only, both])
    unknown = UUIDv7.generate()

    assert ids() == Enum.sort([a_only, b_only, both, source_only])
    assert ids(label_ids: selected) == union
    assert ids(label_ids: selected, label_match: "any") == union
    assert ids(label_ids: selected, label_match: "all") == [both]
    assert ids(label_ids: "#{selected},#{String.upcase(a)}", label_match: "all") == [both]
    assert ids(label_ids: "#{a},#{unknown}", label_match: "all") == []
    assert ids(label_ids: "#{a},#{unknown}", label_match: "any") == Enum.sort([a_only, both])
    assert ids(label_id: a) == Enum.sort([a_only, both])
    assert ids(label_match: "all") == ids()
  end

  test "skill list rejects conflicting and invalid label parameters", %{a: a, b: b} do
    assert %{
             "error" => "validation_error",
             "details" => %{"label_ids" => ["cannot be combined with label_id"]}
           } = library(label_id: a, label_ids: "#{a},#{b}") |> json_response(422)

    for {filters, field} <- [
          {[label_ids: a, label_match: "either"], "label_match"},
          {[label_ids: "#{a},invalid"], "label_ids"},
          {[label_ids: ""], "label_ids"},
          {[label_ids: Enum.join(List.duplicate(a, 51), ",")], "label_ids"},
          {[{"label_ids[]", a}], "label_ids"}
        ] do
      assert %{"error" => "validation_error", "details" => %{^field => [_]}} =
               filters |> library() |> json_response(422)
    end
  end

  test "skill detail still lists direct labels and rejects plural list parameters", %{
    b_only: id,
    b: b
  } do
    assert %{"detail" => %{"id" => ^id}, "labels" => [%{"id" => ^b}]} =
             library(id: id) |> json_response(200)

    for filters <- [[id: id, label_ids: b], [id: id, label_match: "all"]] do
      assert %{"error" => "validation_error"} = filters |> library() |> json_response(422)
    end
  end

  defp submit_skill(name, sources, audit) do
    attrs = %{name: name, body: name, request_id: name, sources: sources}
    assert {:ok, %{"skill_id" => id}} = Skills.submit(attrs, audit)
    id
  end

  defp ids(filters \\ []) do
    assert %{"records" => records} = filters |> library() |> json_response(200)
    records |> Enum.map(&Map.fetch!(&1, "id")) |> Enum.sort()
  end

  defp library(filters) do
    query = URI.encode_query([{:tab, "skill"} | filters])
    get(authenticate(build_conn()), "/api/v1/knowledge-library?#{query}")
  end
end
