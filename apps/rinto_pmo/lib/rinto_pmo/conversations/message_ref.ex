defmodule RintoPMO.Conversations.MessageRef do
  @moduledoc """
  A resource cited by a local topic message. `payload` stores the original
  reference and its position; `ref_type`, `ref_id`, and `ref_document_id` index
  the relationships without changing the original content. Positions also
  preserve historical `reference#N` links, so entries are not deduplicated.
  """

  use RintoPMO, :schema

  alias RintoPMO.Conversations.Message

  @type t :: %__MODULE__{}

  schema "message_refs" do
    # Unknown types may appear in a local topic record.
    field :ref_type, :string
    field :position, :integer
    field :ref_id, UUIDv7
    field :ref_document_id, UUIDv7
    field :payload, :map

    belongs_to :message, Message

    timestamps()
  end

  @doc false
  def changeset(%__MODULE__{} = message_ref \\ %__MODULE__{}, attrs) do
    message_ref
    |> cast(attrs, [:message_id, :ref_type, :position, :ref_id, :ref_document_id, :payload])
    |> validate_required([:ref_type, :position, :payload])
    |> foreign_key_constraint(:message_id)
  end
end
