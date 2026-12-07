defmodule RintoPMO.Requirements.Requirement do
  @moduledoc """
  A requirement belongs to a Project (the business system). Status is a reversible progress marker, not an execution gate.
  """
  use RintoPMO, :schema

  alias RintoPMO.Projects.Project

  @type t :: %__MODULE__{}
  @open_statuses [
    :waiting_analysis,
    :analyzing,
    :waiting_execution,
    :executing,
    :waiting_acceptance,
    :accepting
  ]
  @statuses @open_statuses ++ [:completed, :cancelled]

  def statuses, do: @statuses
  def open_statuses, do: @open_statuses

  schema "requirements" do
    field :title, :string
    field :description, :string, default: ""
    field :priority, :integer, default: 3

    field :status, Ecto.Enum, values: @statuses, default: :waiting_analysis
    field :status_sequence, :integer, default: 1
    field :estimate_optimistic, :integer
    field :estimate_likely, :integer
    field :estimate_pessimistic, :integer
    field :estimate_difficulty, :integer
    field :estimate_complexity, :integer

    field :archived_at, :utc_datetime_usec
    field :planned_start_on, :date
    belongs_to :project, Project
    belongs_to :parent, __MODULE__
    field :child_count, :integer, virtual: true, default: 0
    field :workload, :map, virtual: true
    field :stage, :string, virtual: true
    timestamps()
  end

  @doc false
  def changeset(requirement, attrs) do
    requirement
    |> metadata_changeset(attrs)
    |> reject_fields(attrs, [:parent_id, :status])
  end

  @doc false
  def creation_changeset(requirement, attrs) do
    requirement
    |> metadata_changeset(attrs)
    |> reject_fields(attrs, [:status])
  end

  defp metadata_changeset(requirement, attrs) do
    requirement
    |> cast(attrs, [:title, :description, :priority], empty_values: [])
    |> update_change(:title, &trim_title/1)
    |> validate_required([:title, :priority])
    |> validate_inclusion(:priority, 1..5)
    |> check_constraint(:priority, name: :requirements_priority_check)
    |> validate_length(:title, min: 1, max: 255)
    |> validate_description()
    |> reject_fields(attrs, [
      :project_id,
      :archived_at,
      :planned_start_on,
      :status_sequence,
      :estimate,
      :estimate_optimistic,
      :estimate_likely,
      :estimate_pessimistic,
      :estimate_difficulty,
      :estimate_complexity
    ])
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:parent_id)
    |> check_constraint(:parent_id, name: :requirements_parent_not_self)
  end

  defp trim_title(title) when is_binary(title), do: String.trim(title)
  defp trim_title(title), do: title

  defp validate_description(changeset) do
    if is_nil(get_field(changeset, :description)) do
      add_error(changeset, :description, "cannot be null")
    else
      changeset
    end
  end

  defp reject_fields(changeset, attrs, fields) do
    Enum.reduce(fields, changeset, fn field, changeset ->
      if Map.has_key?(attrs, field) or Map.has_key?(attrs, Atom.to_string(field)) do
        add_error(changeset, field, "is managed by the system")
      else
        changeset
      end
    end)
  end
end
