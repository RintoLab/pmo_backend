defmodule RintoPMO.Conversations.Conversation do
  @moduledoc """
  Local topic for document and proposal work. A topic can cite several documents;
  its related resources are derived from message references rather than stored
  as an owning document. Legacy chat rows remain addressable for provenance,
  but new chat sessions are only created in Multica.
  """

  use RintoPMO, :schema

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Conversations.Message
  alias RintoPMO.Embeddings

  @type t :: %__MODULE__{}

  schema "conversations" do
    field :title, :string
    field :title_source, Ecto.Enum, values: [:auto, :manual]
    field :title_generated_at, :utc_datetime_usec
    field :mode, Ecto.Enum, values: [:actor, :chat], default: :actor
    field :archived_at, :utc_datetime_usec
    field :embedding, Pgvector.Ecto.Vector

    belongs_to :actor, Actor
    belongs_to :assistant_actor, Actor

    has_many :messages, Message, preload_order: [asc: :position]

    timestamps()
  end

  @doc false
  def changeset(%__MODULE__{} = conversation \\ %__MODULE__{}, attrs) do
    conversation
    |> cast(attrs, [:title, :actor_id, :assistant_actor_id, :mode])
    |> validate_required([:mode])
    |> validate_inclusion(:mode, [:actor])
    |> validate_length(:title, max: 255)
    |> put_title_source(named?(attrs))
    |> foreign_key_constraint(:actor_id)
    |> foreign_key_constraint(:assistant_actor_id)
    |> check_constraint(:mode, name: :conversations_assistant_configuration)
    |> Embeddings.invalidate([:title])
  end

  @doc false
  def update_changeset(%__MODULE__{} = conversation, attrs) do
    conversation
    |> cast(attrs, [:title, :assistant_actor_id])
    |> blank_title_to_nil()
    |> validate_length(:title, max: 255)
    |> put_title_source(Map.has_key?(attrs, :title) or Map.has_key?(attrs, "title"))
    |> foreign_key_constraint(:assistant_actor_id)
    |> check_constraint(:mode, name: :conversations_assistant_configuration)
    |> Embeddings.invalidate([:title])
  end

  @doc false
  def archive_changeset(%__MODULE__{archived_at: nil} = conversation) do
    change(conversation, archived_at: DateTime.utc_now())
  end

  def archive_changeset(%__MODULE__{} = conversation), do: change(conversation)

  defp put_title_source(changeset, false), do: changeset

  defp put_title_source(changeset, true) do
    changeset
    |> put_change(:title_source, :manual)
    |> put_change(:title_generated_at, nil)
  end

  defp blank_title_to_nil(changeset) do
    case get_change(changeset, :title) do
      title when is_binary(title) ->
        if String.trim(title) == "", do: put_change(changeset, :title, nil), else: changeset

      _absent_or_nil ->
        changeset
    end
  end

  defp named?(attrs) do
    case Map.get(attrs, :title) || Map.get(attrs, "title") do
      title when is_binary(title) -> String.trim(title) != ""
      _absent_or_nil -> false
    end
  end
end
