defmodule RintoPMO.WorksetPrototypes.Prototype do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.WorksetPrototypes.Bundle

  schema "workset_prototypes" do
    belongs_to :workset, RintoPMO.Reviews.Review
    field :title, :string
    field :entry_path, :string
    field :ready, :boolean, default: false
    field :file_count, :integer, default: 0
    field :byte_size, :integer, default: 0
    timestamps()
  end

  def changeset(prototype, attrs) do
    prototype
    |> cast(attrs, [:title, :entry_path])
    |> validate_required([:title, :entry_path])
    |> validate_length(:title, max: 255, count: :bytes)
    |> validate_format(:title, ~r/\A[^\x00]*\z/)
    |> validate_change(:entry_path, fn :entry_path, path ->
      if Bundle.html_path?(path),
        do: [],
        else: [entry_path: "must be a relative .html or .htm path"]
    end)
  end
end
