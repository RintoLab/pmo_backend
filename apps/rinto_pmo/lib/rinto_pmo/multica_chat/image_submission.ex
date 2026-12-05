defmodule RintoPMO.MulticaChat.ImageSubmission do
  @moduledoc false

  use RintoPMO, :schema

  @rejections [
    :not_configured,
    :invalid_request,
    :unauthorized,
    :forbidden,
    :session_not_found,
    :archived,
    :rejected
  ]

  def definite_rejections, do: @rejections

  schema "chat_image_submissions" do
    field :session_id, Ecto.UUID
    field :actor_id, Ecto.UUID
    field :content_hash, :binary
    field :image_ids, {:array, Ecto.UUID}
    field :state, Ecto.Enum, values: [:pending, :accepted, :bound, :rejected]
    field :receipt, :map
    field :error, Ecto.Enum, values: @rejections

    timestamps()
  end
end
