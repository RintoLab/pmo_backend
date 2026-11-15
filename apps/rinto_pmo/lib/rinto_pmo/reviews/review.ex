defmodule RintoPMO.Reviews.Review do
  @moduledoc "An independent, human-directed review with freely editable notes."
  use RintoPMO, :schema

  schema "reviews" do
    field :title, :string
    field :description, :string, default: ""
    field :status, Ecto.Enum, values: [:open, :completed], default: :open
    field :meta, RintoPMO.Reviews.Meta, default: %{}
    field :archived_at, :utc_datetime_usec
    field :document_count, :integer, virtual: true, default: 0
    timestamps()
  end

  def changeset(review, attrs) do
    review
    |> cast(attrs, [:title, :description, :status, :meta], empty_values: [])
    |> update_change(:title, &trim_title/1)
    |> validate_required([:title, :status])
    |> validate_length(:title, min: 1, max: 255)
    |> validate_description()
  end

  defp trim_title(value) when is_binary(value), do: String.trim(value)
  defp trim_title(value), do: value

  defp validate_description(changeset) do
    if is_nil(get_field(changeset, :description)),
      do: add_error(changeset, :description, "cannot be null"),
      else: changeset
  end
end
