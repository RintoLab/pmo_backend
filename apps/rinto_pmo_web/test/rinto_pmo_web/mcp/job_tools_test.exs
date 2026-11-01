defmodule RintoPMOWeb.MCP.JobToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.Repo
  alias RintoPMOWeb.MCP.Toolsets

  @server Toolsets.server(:architect)

  defp insert_job(state, errors \\ []) do
    Repo.insert!(%Oban.Job{
      worker: "RintoPMO.Tasks.EstimationWorker",
      queue: "default",
      args: %{"task_id" => UUIDv7.generate(), "kind" => "difficulty"},
      state: state,
      errors: errors
    })
  end

  describe "job_show" do
    test "reports a running job without waiting when wait_seconds is zero" do
      job = insert_job("available")

      assert {:ok, data} = call(@server, "job_show", %{"job_id" => job.id, "wait_seconds" => 0})
      assert data.id == job.id
      assert data.status == :running
      assert data.error == nil
    end

    test "reports a job that has already finished" do
      succeeded = insert_job("completed")

      assert {:ok, data} =
               call(@server, "job_show", %{"job_id" => succeeded.id, "wait_seconds" => 0})

      assert data.status == :succeeded

      failed = insert_job("discarded", [%{"error" => "scope changed"}])

      assert {:ok, data} =
               call(@server, "job_show", %{"job_id" => failed.id, "wait_seconds" => 0})

      assert data.status == :failed
      assert data.error =~ "scope changed"
    end

    test "says a pruned job is over instead of returning an error" do
      assert {:ok, message} = call(@server, "job_show", %{"job_id" => 999_999_999})
      assert message =~ "pruned"
      assert message =~ "re-read the requirement"
    end
  end
end
