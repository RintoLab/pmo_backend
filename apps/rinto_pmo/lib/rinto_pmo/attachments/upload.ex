defmodule RintoPMO.Attachments.Upload do
  @moduledoc "An issued upload application, not yet an attachment."

  use RintoPMO, :schema

  alias RintoPMO.Actors.Actor

  @type t :: %__MODULE__{}

  # RFC HTTP token and quoted-string, restricted to safe ASCII field values.
  # Keep the exact declaration; S3 policy and HEAD must agree on it.
  @media_type ~r/\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\/[!#$%&'*+.^_`|~0-9A-Za-z-]+(?: *; *[!#$%&'*+.^_`|~0-9A-Za-z-]+=(?:[!#$%&'*+.^_`|~0-9A-Za-z-]+|"(?:[ !#-\[\]-~]|\\[ -~])*"))*\z/

  schema "attachment_uploads" do
    field :filename, :string
    field :extension, :string
    field :content_type, :string
    field :purpose, Ecto.Enum, values: [:general, :chat_image], default: :general
    field :bind_expires_at, :utc_datetime_usec
    field :chat_submission_id, Ecto.UUID
    field :chat_snapshot, :map
    field :chat_bound, :boolean, default: false

    belongs_to :actor, Actor

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(%__MODULE__{} = upload, attrs) do
    upload
    |> cast(attrs, [:filename, :content_type])
    |> validate_required([:actor_id, :content_type, :bind_expires_at])
    |> validate_length(:filename, max: 255)
    |> validate_length(:content_type, max: 255, count: :bytes)
    |> validate_format(:content_type, @media_type)
    |> foreign_key_constraint(:actor_id)
  end
end
