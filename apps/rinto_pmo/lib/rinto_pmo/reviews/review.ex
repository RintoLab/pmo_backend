defmodule RintoPMO.Reviews.Review do
  @moduledoc "A project-scoped collection of freely editable review notes."
  use RintoPMO, :schema

  schema "reviews" do
    field :title, :string
    field :description, :string, default: ""
    field :archived_at, :utc_datetime_usec
    field :document_count, :integer, virtual: true, default: 0
    belongs_to :project, RintoPMO.Projects.Project
    timestamps()
  end

  def changeset(review, attrs) do
    review
    |> cast(attrs, [:title, :description], empty_values: [])
    |> update_change(:title, &trim_title/1)
    |> validate_required([:title])
    |> validate_length(:title, min: 1, max: 255)
    |> validate_description()
    |> foreign_key_constraint(:project_id)
  end

  defp trim_title(value) when is_binary(value), do: String.trim(value)
  defp trim_title(value), do: value

  defp validate_description(changeset) do
    if is_nil(get_field(changeset, :description)),
      do: add_error(changeset, :description, "cannot be null"),
      else: changeset
  end
end
