defmodule RintoPMO.Actors.Actor do
  @moduledoc """
  The installation owner or an agent synchronized from Multica.

  Source-less rows are retained only for existing foreign keys. The legacy
  kind and default flag are decoded for existing history, not writable identity
  attributes. The installation token is configured, not stored here.
  """

  use RintoPMO, :schema

  @type t :: %__MODULE__{}

  schema "actors" do
    field :kind, Ecto.Enum, values: [:human, :agent, :ai]
    field :source, Ecto.Enum, values: [:human, :multica]
    field :name, :string
    field :description, :string
    field :avatar_url, :string
    field :archived_at, :utc_datetime_usec
    field :enabled, :boolean, default: true
    field :default, :boolean, default: false

    timestamps()
  end

  @doc false
  def changeset(actor \\ %__MODULE__{source: :human}, attrs)

  def changeset(%__MODULE__{source: :human} = actor, attrs) do
    actor
    |> cast(attrs, [:kind, :name, :description, :enabled, :avatar_url])
    |> validate_required([:kind, :name, :enabled])
    |> validate_inclusion(:kind, [:human])
    |> validate_length(:name, max: 255)
    |> validate_change(:avatar_url, &validate_avatar_url/2)
    |> unique_constraint(:kind, name: :actors_one_human, message: "human actor already exists")
  end

  def changeset(%__MODULE__{} = actor, _attrs) do
    actor
    |> change()
    |> add_error(:kind, "only the human profile can be edited")
  end

  defp validate_avatar_url(:avatar_url, url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        []

      _invalid ->
        [avatar_url: "must be an absolute HTTP or HTTPS URL without credentials"]
    end
  end
end
