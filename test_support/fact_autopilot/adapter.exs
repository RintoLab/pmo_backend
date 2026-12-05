defmodule FactAutopilot.Adapter do
  @moduledoc "Trusted PMO-side handoff. Not an HTTP endpoint or an MCP tool."
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.Facts
  alias RintoPMO.Repo

  @type_name "fact.exploration_requested"
  @ids ~w(fact_id revision_id exploration_request_id)

  def assignment(%{
        "event" => @type_name,
        "eventPayload" => %{
          "source" => "pmo",
          "type" => @type_name,
          "event_id" => event,
          "payload" => %{"change" => "exploration_requested"} = payload
        }
      })
      when is_binary(event) do
    # Verify the stored occurrence, not an editable issue description. Read the
    # investigated snapshot even if another version has become current since.
    with %Receipt{payload: ^payload} <-
           Repo.get_by(Receipt, source: "pmo", type: @type_name, event_id: event),
         {:ok, snapshot} <-
           Facts.approval(%{id: payload["fact_id"], revision_id: payload["revision_id"]}) do
      {:ok,
       payload
       |> Map.take(@ids ++ ["question"])
       |> Map.put("event_id", event)
       |> Map.put("snapshot", Map.take(snapshot, [:subject, :statement, :applies_to, :evidence]))}
    else
      _ -> {:error, :unknown_occurrence}
    end
  end

  def assignment(_), do: {:error, :not_an_exploration}

  def submit(run, %{"evidence" => evidence} = report, audit) do
    with {:ok, assignment} <- assignment(run),
         keys = ["event_id" | @ids],
         true <- Map.take(report, keys) == Map.take(assignment, keys) do
      # Only the stored request selects the write target. The domain locks the
      # fact and decides eligibility *now*, including replay after completion.
      Facts.complete_exploration(
        %{exploration_request_id: assignment["exploration_request_id"], evidence: evidence},
        audit
      )
    else
      false -> {:error, :report_target_mismatch}
      error -> error
    end
  end

  def submit(_, _, _), do: {:error, :invalid_report}
end
