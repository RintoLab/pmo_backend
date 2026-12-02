defmodule RintoPMO.Notify.Registration do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "notify_registrations" do
    field :name, :string
    field :bot_id, :binary_id
    field :state, :string
    field :brand, :string
    field :device_code, :binary, redact: true
    field :device_code_plaintext, :boolean, default: false
    field :verification_url, :string, redact: true
    field :expires_at, :utc_datetime_usec
    field :poll_after, :utc_datetime_usec
    field :interval, :integer
    field :poll_token, :binary_id
    field :error_code, :string
    timestamps(type: :utc_datetime_usec)
  end
end
