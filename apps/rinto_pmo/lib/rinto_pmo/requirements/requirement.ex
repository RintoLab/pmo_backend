defmodule RintoPMO.Requirements.Requirement do
  @moduledoc """
  A requirement captures business work. Status is a reversible progress marker, not an execution gate.
  """
  use RintoPMO, :schema

  @type t :: %__MODULE__{}
  @open_statuses [:backlog, :in_design, :todo, :in_progress]
  @closed_statuses [:done, :cancelled]
  @statuses @open_statuses ++ @closed_statuses
  @timed_statuses [:in_design, :in_progress]

  def statuses, do: @statuses
  def open_statuses, do: @open_statuses
  def closed_statuses, do: @closed_statuses
  def timed_statuses, do: @timed_statuses
  def status_values, do: Enum.map(@statuses, &Atom.to_string/1)
  def status_values_message, do: "must be one of: " <> Enum.join(status_values(), ", ")

  schema "requirements" do
    field :title, :string
    field :description, :string, default: ""
    field :priority, :integer, default: 3
    field :content_source, Ecto.Enum, values: [:dedicated], default: :dedicated
    field :document_id, UUIDv7
    field :body_revision_id, UUIDv7, virtual: true
    field :body_blocks, {:array, :map}, virtual: true

    field :status, Ecto.Enum, values: @statuses, default: :backlog
    field :status_sequence, :integer, default: 1
    field :estimate_optimistic, :integer
    field :estimate_likely, :integer
    field :estimate_pessimistic, :integer
    field :estimate_difficulty, :integer
    field :estimate_complexity, :integer

    field :archived_at, :utc_datetime_usec
    field :planned_start_on, :date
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
