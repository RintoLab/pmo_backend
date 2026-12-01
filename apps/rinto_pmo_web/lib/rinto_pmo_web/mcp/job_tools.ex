defmodule RintoPMOWeb.MCP.JobTools do
  @moduledoc """
  Looking up a job that was started but whose result nobody has seen yet.

  Look up a previously returned job ID without blocking every call.

  A pruned job is not an error. Pruning only reaches jobs that are over, so the
  answer to "is it still going" is no, and the caller should re-read the thing
  the job was going to change.
  """

  alias RintoPMO.Jobs
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.JobJSON

  # Below nginx's default 60-second proxy read timeout, so a caller that waits
  # the longest still gets its answer through the proxy.
  @max_wait_seconds 30

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  @doc false
  def tools do
    [
      Tool.new("job_show", &__MODULE__.job_show/2,
        title: "Show a background job",
        description:
          "Looks up a background job by its returned job ID. While the job is running, " <>
            "`wait_seconds` (0 to 30, default 0) is how long to wait, checking once a " <>
            "second and returning as soon as it finishes. Keep the id and ask again until " <>
            "status is not running; on failed, read `error` and do not retry automatically. " <>
            "A job that has been pruned comes back as an ordinary note saying to stop waiting " <>
            "and re-read the affected resource -- pruning only reaches finished jobs.",
        input_schema:
          Schema.object(
            %{
              "job_id" => Schema.integer("The background job ID", minimum: 1),
              "wait_seconds" =>
                Schema.integer("Seconds to wait for a running job, 0 to 30",
                  minimum: 0,
                  maximum: @max_wait_seconds
                )
            },
            ["job_id"]
          ),
        annotations: Tool.read_only()
      )
    ]
  end

  @doc false
  def job_show(%{"job_id" => id} = args, _ctx) do
    Reply.run(fn -> await(id, Map.get(args, "wait_seconds", 0)) end)
  end

  # One fetch and return when the caller asked not to wait, or the job is
  # already over. Only a running job with time left sleeps, so a finished or
  # pruned answer costs one query and no delay.
  defp await(id, seconds) do
    case Jobs.fetch(id) do
      {:ok, %{status: :running}} when seconds > 0 ->
        Process.sleep(1_000)
        await(id, seconds - 1)

      {:ok, job} ->
        {:ok, JobJSON.data(job)}

      :error ->
        {:ok, "job:#{id} pruned; the job is over. Stop waiting and re-read the requirement."}
    end
  end
end
