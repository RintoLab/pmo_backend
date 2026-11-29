defmodule RintoPMO.PublishWebhooks.Rule do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.PublishWebhooks.Destination

  @type t :: %__MODULE__{}

  schema "publish_webhook_rules" do
    field :name, :string
    field :enabled, :boolean, default: false
    field :scope, Ecto.Enum, values: [:all, :project]
    belongs_to :project, RintoPMO.Projects.Project
    field :destination_url, :string, virtual: true, redact: true
    field :destination, :binary, redact: true
    field :destination_host, :string

    timestamps()
  end

  def changeset(rule, attrs) do
    rule
    |> cast(attrs, [:name, :enabled, :scope, :project_id])
    |> cast(attrs, [:destination_url], empty_values: [], force_changes: true)
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name, :enabled, :scope])
    |> validate_length(:name, max: 120)
    |> validate_scope()
    |> configure_destination()
    |> foreign_key_constraint(:project_id)
  end

  defp validate_scope(changeset) do
    case {get_field(changeset, :scope), get_field(changeset, :project_id)} do
      {:project, nil} ->
        add_error(changeset, :project_id, "is required for project scope")

      {:all, id} when not is_nil(id) ->
        add_error(changeset, :project_id, "must be null for all projects")

      _ ->
        changeset
    end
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
