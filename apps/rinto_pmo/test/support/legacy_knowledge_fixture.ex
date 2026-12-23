defmodule RintoPMO.LegacyKnowledgeFixture do
  @moduledoc false

  alias RintoPMO.Knowledge.{Facts, HabitManagement, Habits}
  alias RintoPMO.Repo

  @legacy [Facts, Habits, HabitManagement]

  # Seed historical events and snapshots in the disposable test database.
  # The compatibility surface is read/decide only after the cutover. These
  # fixture calls replay historical writers, not a published write route.
  def register(context, attrs, audit) when context in @legacy,
    do: old_database(fn -> context.register(attrs, audit) end)

  def propose(context, attrs, audit) when context in [Facts, Habits],
    do: old_database(fn -> context.propose(attrs, audit) end)

  def update(context, attrs, audit) when context == HabitManagement,
    do: old_database(fn -> context.update(attrs, audit) end)

  def complete_exploration(context, attrs, audit) when context == Facts,
    do: old_database(fn -> context.complete_exploration(attrs, audit) end)

  def import_snapshot(operation), do: old_database(operation)

  defp old_database(operation) do
    Repo.checkout(fn ->
      Repo.query!("SET session_replication_role = replica")

      try do
        operation.()
      after
        Repo.query!("SET session_replication_role = origin")
      end
    end)
  end
end
