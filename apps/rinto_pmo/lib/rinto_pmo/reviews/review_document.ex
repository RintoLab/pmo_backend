defmodule RintoPMO.Reviews.ReviewDocument do
  @moduledoc "Markdown owned by exactly one review, saved directly with a version guard."
  use RintoPMO, :schema

  schema "review_documents" do
    field :title, :string
    field :markdown, :string, default: ""
    field :version, :integer, default: 1
    field :base_version, :integer, virtual: true
    field :content_source, Ecto.Enum, values: [:legacy, :dedicated], default: :legacy
    belongs_to :content_document, RintoPMO.Documents.Document, foreign_key: :document_id
    field :revision_id, UUIDv7, virtual: true
    field :document_revision_id, UUIDv7, virtual: true
    field :result, :string, virtual: true
    field :creator_id, UUIDv7, virtual: true
    field :blocks, :any, virtual: true
    belongs_to :review, RintoPMO.Reviews.Review
    timestamps()
  end

  def changeset(document, attrs) do
    document
    |> cast(attrs, [:title, :markdown], empty_values: [])
    |> update_change(:title, &trim_title/1)
    |> validate_required([:title])
    |> validate_length(:title, min: 1, max: 255)
    |> validate_format(:title, ~r/\A[^\r\n\x00]+\z/u, message: "must be one line")
    |> validate_markdown()
  end

  def update_changeset(document, attrs) do
    document
    |> changeset(attrs)
    |> cast(attrs, [:base_version], empty_values: [])
    |> validate_required([:base_version])
    |> validate_number(:base_version, greater_than: 0)
  end

  defp trim_title(value) when is_binary(value), do: String.trim(value)
  defp trim_title(value), do: value

  defp validate_markdown(changeset) do
    if is_nil(get_field(changeset, :markdown)),
      do: add_error(changeset, :markdown, "cannot be null"),
      else: changeset
  end
end
