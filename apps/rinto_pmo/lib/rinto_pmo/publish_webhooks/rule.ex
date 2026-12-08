defmodule RintoPMO.PublishWebhooks.Rule do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.PublishWebhooks.Destination

  @type t :: %__MODULE__{}

  schema "publish_webhook_rules" do
    field :name, :string
    field :enabled, :boolean, default: false
    field :destination_url, :string, virtual: true, redact: true
    field :destination, :binary, redact: true
    field :destination_host, :string

    timestamps()
  end

  def changeset(rule, attrs) do
    rule
    |> cast(attrs, [:name, :enabled])
    |> cast(attrs, [:destination_url], empty_values: [], force_changes: true)
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name, :enabled])
    |> validate_length(:name, max: 120)
    |> configure_destination()
  end

  defp configure_destination(changeset) do
    case fetch_change(changeset, :destination_url) do
      {:ok, url} when is_binary(url) ->
        case Destination.protect(url) do
          {:ok, encrypted, host} ->
            changeset
            |> put_change(:destination, encrypted)
            |> put_change(:destination_host, host)

          {:error, :key_unavailable} ->
            add_error(changeset, :destination_url, "webhook encryption is unavailable")

          {:error, _reason} ->
            add_error(changeset, :destination_url, "must be a valid, permitted HTTP or HTTPS URL")
        end

      {:ok, nil} ->
        add_error(changeset, :destination_url, "can't be blank")

      :error ->
        # A new rule needs an address. An update can leave it in place.
        if get_field(changeset, :destination),
          do: changeset,
          else: add_error(changeset, :destination_url, "can't be blank")
    end
  end
end
