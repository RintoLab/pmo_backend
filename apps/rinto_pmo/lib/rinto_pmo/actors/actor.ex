defmodule RintoPMO.Actors.Actor do
  @moduledoc """
  A human or AI participant used for PMO attribution, not runtime configuration.

  The installation token is configured on the server, not stored on an actor.
  The default AI actor is the byline for document proposals. It is
  reserved for setup and cannot be chosen by a caller. Multica chat agents
  come from Multica and are not represented by these rows.
  """

  use RintoPMO, :schema

  @type t :: %__MODULE__{}

  schema "actors" do
    field :kind, Ecto.Enum, values: [:human, :ai]
    field :name, :string
    field :description, :string
    field :avatar_url, :string
    field :enabled, :boolean, default: true
    field :default, :boolean, default: false

    timestamps()
  end

  @doc false
  def changeset(%__MODULE__{} = actor \\ %__MODULE__{}, attrs) do
    actor
    |> cast(attrs, [:kind, :name, :description, :enabled, :avatar_url])
    |> validate_required([:kind, :name, :enabled])
    |> validate_kind(actor.kind)
    |> validate_avatar()
  end

  @doc "The stand-in for an AI nobody named, created only by setup."
  def default_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:name, :description])
    |> validate_required([:name])
    |> put_change(:kind, :ai)
    |> put_change(:default, true)
    |> unique_constraint(:default, name: :actors_one_default)
  end

  defp validate_avatar(changeset) do
    kind = get_field(changeset, :kind)

    validate_change(changeset, :avatar_url, fn
      :avatar_url, _url when kind != :human ->
        [avatar_url: "can only be set for a human actor"]

      :avatar_url, url ->
        case URI.new(url) do
          {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
          when scheme in ["http", "https"] and is_binary(host) and host != "" ->
            []

          _invalid ->
            [avatar_url: "must be an absolute HTTP or HTTPS URL without credentials"]
        end
    end)
  end

  defp validate_kind(changeset, nil), do: changeset

  defp validate_kind(changeset, _existing) do
    if changed?(changeset, :kind),
      do: add_error(changeset, :kind, "cannot change kind of actor"),
      else: changeset
  end
end
