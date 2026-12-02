defmodule RintoPMO.Notify.Bot do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "notify_bots" do
    field :deleted_at, :utc_datetime_usec
    field :name, :string
    field :app_id, :string
    field :secret, :binary, redact: true
    field :secret_plaintext, :boolean, default: false
    field :brand, :string
    field :tenant_key, :string, redact: true
    field :open_id, :string, redact: true
    field :binding_version, :integer, default: 0
    field :state, :string
    field :error_code, :string
    field :default, :boolean, default: false
    field :test_id, :binary_id
    field :challenge_digest, :binary, redact: true
    field :challenge_id, :binary_id
    field :challenge_expires_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  def credential(%__MODULE__{secret_plaintext: true, secret: secret})
      when is_binary(secret) and byte_size(secret) > 0,
      do: {:ok, secret}

  def credential(_bot), do: {:error, :credentials_unavailable}
end
