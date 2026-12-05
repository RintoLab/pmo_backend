# Run only against the isolated database seeded by habit_revision_migration.before.sql.
import ExUnit.Assertions

alias RintoPMO.Knowledge.{Facts, Habits, Skills}
alias RintoPMO.Repo

active = "11400000-0000-7000-8000-000000000001"
archived = "11400000-0000-7000-8000-000000000002"
missing = "11400000-0000-7000-8000-000000000003"
archived_pending = "11400000-0000-7000-8000-000000000004"
initial = "11400000-0000-7000-8000-000000000005"
skill = "11600000-0000-7000-8000-000000000002"
audit = %{actor_id: "11100000-0000-7000-8000-000000000001", channel: "mcp"}

assert {:ok, [%{statement: "Existing formal statement"}]} = Facts.list()

assert {:ok, [%{habit_id: ^active, content_seq: 4, statement: "Known active body"}]} =
         Habits.list()

assert {:error, :not_found} = Habits.show(%{id: archived})
assert {:error, :not_found} = Habits.show(%{id: missing})
assert {:error, :not_found} = Habits.show(%{id: archived_pending})

assert {:ok, candidates} = Habits.list_candidates()
assert Enum.sort(Enum.map(candidates, & &1.habit_id)) == [missing, initial]

assert %{revision_id: pending, content_seq: 3, current_revision_id: nil} =
         Enum.find(candidates, &(&1.habit_id == missing))

assert {:ok, [_ | _]} = Habits.list_labels(missing)

assert {:ok,
        %{
          approved: true,
          sources: [%{habit_id: ^missing, content_seq: 7, review_needed: true} | _]
        }} =
         Skills.show(skill, false)

assert {:error, :verified} =
         Repo.transact(fn ->
           assert {:ok, %{content_seq: 3}} =
                    Habits.confirm(
                      %{id: missing, revision_id: pending, expected_current_revision_id: nil},
                      audit
                    )

           assert {:ok, %{"revision_id" => next}} =
                    Habits.propose(
                      %{
                        id: missing,
                        base_revision_id: pending,
                        statement: "New proposal",
                        request_id: "isolated-upgrade"
                      },
                      audit
                    )

           assert {:ok, %{content_seq: 8}} = Habits.approval(%{id: missing, revision_id: next})

           assert {:ok, %{content_seq: 3, revisions: []}} =
                    Habits.show(%{id: missing, include_revisions: true})

           assert {:ok, %{sources: [%{habit_id: ^missing, content_seq: 7} | _]}} =
                    Skills.show(skill, false)

           {:error, :verified}
         end)

IO.puts("Migrated Habit Context and Skill provenance assertions passed")
