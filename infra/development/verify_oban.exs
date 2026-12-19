# Require in the ONLY running API VM, not with a separate mix run.
defmodule SandboxOban do
  alias RintoPMO.Repo

  def check do
    :dev = Mix.env()

    for {queue, limit} <- [default: 10, publish_webhooks: 5, embeddings: 1, notify: 1] do
      %{paused: false, limit: ^limit} = Oban.check_queue(queue: queue)
      IO.puts("oban: #{queue} running, limit #{limit}")
    end

    %{node: node, uuid: uuid} = Oban.check_queue(queue: :default)

    [[high, since]] =
      rows("SELECT coalesce(max(id), 0), now() AT TIME ZONE 'UTC' FROM oban_jobs", [])

    await_cron([high, since, node, uuid], System.monotonic_time(:second) + 150)
  end

  defp await_cron(params, deadline) do
    jobs =
      rows(
        """
        SELECT id, attempt FROM oban_jobs
        WHERE id > $1 AND inserted_at >= $2 AND attempted_at >= $2 AND completed_at >= attempted_at
          AND state = 'completed' AND attempt >= 1 AND queue = 'default'
          AND worker = 'RintoPMO.Notify.RecoveryWorker'
          AND meta @> '{"cron":true,"cron_expr":"* * * * *"}'::jsonb
          AND attempted_by[1] = $3 AND attempted_by[2] = $4
        LIMIT 1
        """,
        params
      )

    case jobs do
      [[id, attempt]] ->
        IO.puts("oban: new default RecoveryWorker cron job #{id} completed, attempt #{attempt}")

      [] ->
        if System.monotonic_time(:second) >= deadline, do: throw(:timeout)
        Process.sleep(1000)
        await_cron(params, deadline)
    end
  end

  defp rows(sql, params), do: Repo.query!(sql, params, log: false).rows
end

try do
  SandboxOban.check()
catch
  _, _ ->
    IO.puts(:stderr, "oban: queue or cron consumption check failed")
    System.halt(1)
end
