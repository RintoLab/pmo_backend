defmodule RintoPMO.Knowledge.HabitExplorationTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.Habits
  alias RintoPMO.LegacyKnowledgeFixture

  setup do
    author = insert(:multica_agent)
    audit = %{actor_id: author.id, channel: "mcp"}

    assert {:ok, %{"habit_id" => id, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               Habits,
               %{statement: "Prefer written handoffs", request_id: "create"},
               audit
             )

    %{
      request: %{id: id, revision_id: revision, question: "Which teams?", request_id: "ask"},
      audit: audit
    }
  end

  test "malformed text and another resource's revision cannot create a request", %{
    request: request,
    audit: audit
  } do
    for text <- [<<255>>, "test\0", "\n\t", String.duplicate("a", 8_193)] do
      assert {:error, :validation_error, %{question: [_]}} =
               Habits.request_exploration(%{request | question: text}, audit)
    end

    other = Ecto.UUID.generate()

    assert {:error, :not_found} =
             Habits.request_exploration(%{request | revision_id: other}, audit)

    refute Repo.get_by(Receipt, type: "habit.exploration_requested")

    assert {:ok, first} = Habits.request_exploration(request, audit)

    assert {:error, :request_id_conflict} =
             Habits.request_exploration(%{request | question: "Different"}, audit)

    assert {:ok, _} = Habits.reject(Map.take(request, [:id, :revision_id]), audit)
    assert {:ok, ^first} = Habits.request_exploration(request, audit)

    assert {:error, {:habit_revision_conflict, _}} =
             Habits.request_exploration(%{request | request_id: "new-after-rejection"}, audit)
  end
end
