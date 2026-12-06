defmodule RintoPMO.EventBus.FactCardAction do
  @moduledoc false

  # Only v2 submission events are actionable. Other events or old snapshots
  # without v2 pointers can still render the read-only revision link.
  def candidate(%{type: type, payload: payload}) do
    case payload do
      %{
        "resource_id" => id,
        "change" => change,
        "revision_id" => revision,
        "pending_revision_id" => revision,
        "current_revision_id" => base,
        "confirmation" => %{
          "revision_id" => revision,
          "expected_current_revision_id" => base
        }
      }
      when is_binary(id) and is_binary(revision) and
             ((type == "fact.created" and change == "created") or
                (type == "fact.updated" and change == "corrected")) ->
        {:ok, %{"id" => id, "revision_id" => revision, "expected_current_revision_id" => base}}

      _ ->
        :none
    end
  end
end
