defmodule RintoPMO.EventBus.Gitea do
  @moduledoc "Normalizes native Gitea Actions workflow_run events."

  @conclusions ~w(success failure cancelled skipped)
  @started "gitea.workflow_run.started"
  @completed "gitea.workflow_run.completed"

  def event_types, do: [@started, @completed]

  @spec parse([{String.t(), String.t()}], map()) ::
          {:ok, %{type: String.t(), key: String.t(), payload: map()}}
          | :ignored
          | {:error, :invalid_fields}
  def parse(headers, body) do
    event_types = for {"x-gitea-event", value} <- headers, do: value

    case event_types do
      ["workflow_run"] -> workflow_run(body)
      [] -> {:error, :invalid_fields}
      _ -> :ignored
    end
  end

  defp workflow_run(%{"action" => "in_progress"} = body),
    do: normalize(body, @started, "in_progress")

  defp workflow_run(
         %{"action" => "completed", "workflow_run" => %{"conclusion" => result}} = body
       )
       when result in @conclusions,
       do: normalize(body, @completed, result)

  defp workflow_run(%{"action" => action}) when action in ["requested", "queued", "waiting"],
    do: :ignored

  defp workflow_run(_), do: {:error, :invalid_fields}

  defp normalize(
         %{
           "repository" => %{"full_name" => repo},
           "workflow" => %{"name" => workflow},
           "workflow_run" => %{"id" => id} = run
         },
         type,
         status
       )
       when is_integer(id) and id > 0 and is_binary(repo) and is_binary(workflow) do
    with {:ok, _parts} <- repository_parts(repo),
         true <- valid_text?(workflow),
         attempt when is_integer(attempt) and attempt >= 0 <- Map.get(run, "run_attempt", 0) do
      # Status updates and transport retries need not share a delivery ID.
      # Both conclusion variants and repeat starts share one key per phase.
      {:ok,
       %{
         type: type,
         key: "#{id}:#{attempt}:#{type}",
         payload: %{
           "repository" => repo,
           "workflow" => workflow,
           "run_id" => id,
           "run_attempt" => attempt,
           "status" => status
         }
       }}
    else
      _ -> {:error, :invalid_fields}
    end
  end

  defp normalize(_, _, _), do: {:error, :invalid_fields}

  @doc false
  def repository_parts(repo) do
    case String.split(repo, "/", parts: 3) do
      [owner, name] = parts ->
        if Enum.all?(parts, &valid_repo_part?/1) and valid_text?(owner) and valid_text?(name),
          do: {:ok, parts},
          else: {:error, :invalid_fields}

      _ ->
        {:error, :invalid_fields}
    end
  end

  defp valid_repo_part?(value), do: value not in [".", ".."] and not String.contains?(value, "\\")

  defp valid_text?(value) do
    byte_size(value) in 1..512 and String.valid?(value) and String.trim(value) != "" and
      not String.contains?(value, <<0>>)
  end
end
