defmodule RintoPMO.EventBus.FactCardAction do
  @moduledoc false

  @candidate_events [
    {"fact.revision_proposed", "created"},
    {"fact.revision_proposed", "corrected"},
    {"fact.revision_proposed", "edited"},
    {"fact.created", "created"},
    {"fact.updated", "corrected"}
  ]

  # Validate the concrete snapshot for new proposals and for callbacks on
  # previously delivered cards. Old receipt types are not routable aliases.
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
      when is_binary(id) and is_binary(revision) and {type, change} in @candidate_events ->
        {:ok, %{"id" => id, "revision_id" => revision, "expected_current_revision_id" => base}}

      _ ->
        :none
    end
  end
end
