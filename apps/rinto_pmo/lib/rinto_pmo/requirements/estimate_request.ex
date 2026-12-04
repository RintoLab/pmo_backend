defmodule RintoPMO.Requirements.EstimateRequest do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Requirements.{Requirement, Timeline}

  schema "requirement_estimate_requests" do
    belongs_to :requirement, Requirement
    belongs_to :requested_by_actor, Actor, foreign_key: :requested_by
    belongs_to :estimated_by_actor, Actor, foreign_key: :estimated_by
    field :kind, Ecto.Enum, values: [:initial, :reestimate]
    field :state, Ecto.Enum, values: [:pending, :failed, :succeeded]
    field :attempt, :integer
    field :scope_revision, :integer
    field :status_sequence, :integer
    field :cutoff_at, :utc_datetime_usec
    field :effective_microseconds, :integer
    field :input, :map
    field :result, :map
    field :current_at_submission, :boolean
    field :resolved_at, :utc_datetime_usec
    field :failure_reason, :string
  end

  def view(request) do
    request
    |> Map.take(
      ~w(id requirement_id requested_by estimated_by kind state attempt scope_revision status_sequence cutoff_at input result current_at_submission resolved_at failure_reason)a
    )
    |> Map.put(:basis, :remaining)
    |> Map.put(:effective_seconds_at_cutoff, Timeline.seconds(request.effective_microseconds))
  end
end
