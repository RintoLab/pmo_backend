defmodule RintoPMO.RequirementMulticaIssueConcurrencyTest do
  use ExUnit.Case, async: false

  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Repo
  alias RintoPMO.Requirements

  test "concurrent retries on separate connections leave just one binding" do
    requirement = db(fn -> insert(:requirement) end)

    on_exit(fn ->
      db(fn ->
        Repo.delete!(requirement)
        Repo.delete!(requirement.project)
      end)
    end)

    issue_id = Ecto.UUID.generate()
    parent = self()

    tasks =
      for slug <- ["workspace-one", "workspace-two"] do
        Task.async(fn ->
          db(fn ->
            send(parent, {:ready, self()})

            receive do
              :bind -> Requirements.bind_requirement_issue(requirement.id, issue_id, slug)
            end
          end)
        end)
      end

    for %Task{pid: pid} <- tasks do
      assert_receive {:ready, ^pid}, 5_000
    end

    Enum.each(tasks, &send(&1.pid, :bind))

    binding = %{requirement_id: requirement.id, issue_id: issue_id}
    assert Task.await_many(tasks) == [{:ok, binding}, {:ok, binding}]

    assert [%{issue_id: ^issue_id, workspace_slug: slug}] =
             db(fn -> Requirements.list_multica_issues(requirement) end)

    assert slug in ["workspace-one", "workspace-two"]
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
