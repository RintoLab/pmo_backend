defmodule RintoPMO.Tasks.SyncItem do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :key, :string
    field :title, :string
    field :description, :string
  end

  def changeset(item, attrs) do
    item
    |> cast(attrs, [:key, :title, :description])
    |> validate_required([:key, :title])
    |> validate_format(:key, ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/)
    |> validate_length(:title, max: 255)
    |> reject_unknown(attrs, ~w(key title description))
  end

  def reject_unknown(changeset, attrs, allowed) do
    case Enum.map(Map.keys(attrs), &to_string/1) -- allowed do
      [] -> changeset
      keys -> add_error(changeset, :base, "unsupported fields: #{Enum.join(keys, ", ")}")
    end
  end
end
