defmodule RintoPMO.Documents.Category do
  @moduledoc false
  use RintoPMO, :schema

  schema "document_categories" do
    field :name, :string
    field :position, :integer, default: 0
    has_many :documents, RintoPMO.Documents.Document
    timestamps()
  end

  def changeset(category, attrs) do
    category
    |> cast(attrs, [:name, :position])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name, :position])
    |> validate_number(:position, greater_than_or_equal_to: 0)
    |> unique_constraint(:name, name: :document_categories_normalized_name_index)
  end
end
