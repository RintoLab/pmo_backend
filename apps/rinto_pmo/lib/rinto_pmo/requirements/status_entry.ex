defmodule RintoPMO.Requirements.StatusEntry do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Requirements.Requirement

  @statuses Requirement.statuses()

  schema "requirement_status_entries" do
    belongs_to :requirement, Requirement
    belongs_to :actor, Actor
    field :sequence, :integer
    field :scope_revision, :integer
    field :from_status, Ecto.Enum, values: @statuses
    field :to_status, Ecto.Enum, values: @statuses
    field :occurred_at, :utc_datetime_usec
    field :command_id, Ecto.UUID
    field :source, :string
    field :review_evidence, :map
    field :leaf_at_transition, :boolean
  end

  def view(entry) do
    Map.take(
      entry,
      ~w(id requirement_id actor_id sequence scope_revision from_status to_status occurred_at command_id source review_evidence leaf_at_transition)a
    )
  end
end
