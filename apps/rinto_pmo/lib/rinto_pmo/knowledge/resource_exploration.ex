defmodule RintoPMO.Knowledge.ResourceExploration do
  @moduledoc "Admits a resource-level notification without changing knowledge or review state."
  use RintoPMO, :context

  alias RintoPMO.{Actors, EventBus}
  alias RintoPMO.Knowledge.{Fact, Input, Request}

  def fields do
    [id: :id, request_id: {:nonblank, 128}, target_actor_id: :id, guidance: {:nonblank, 8_192}]
  end

  def request(type, attrs) when type in [:fact, :habit] do
    with {:ok, input} <- Input.parse(attrs, fields()) do
      fingerprint = Map.take(input, [:target_actor_id, :guidance])

      Request.run("#{type}.resource_exploration", input.id, input.request_id, fingerprint, fn ->
        admit(type, input)
      end)
    end
  end

  defp admit(type, input) do
    with :ok <- active_resource(type, input.id),
         :ok <- available_actor(input.target_actor_id),
         {:ok, %{receipt_id: receipt_id}} <-
           EventBus.record_resource_exploration(
             type,
             input.id,
             input.target_actor_id,
             input.guidance
           ) do
      {:ok, %{"receipt_id" => receipt_id, "status" => "submitted"}}
    end
  end

  # The read locks keep eligibility stable until the receipt and idempotency
  # reservation commit. Neither a revision nor a review pointer is a target.
  defp active_resource(type, id) do
    query = from f in Fact.of_type(type), where: f.id == ^id, lock: "FOR SHARE"

    case Repo.one(query) do
      %Fact{archived_at: nil} -> :ok
      %Fact{type: :fact} -> {:error, :fact_archived}
      %Fact{type: :habit} -> {:error, :habit_archived}
      nil -> {:error, :not_found}
    end
  end

  defp available_actor(id) do
    if Actors.lock_active_multica_agent?(id),
      do: :ok,
      else: {:error, :ineligible_exploration_actor}
  end
end
