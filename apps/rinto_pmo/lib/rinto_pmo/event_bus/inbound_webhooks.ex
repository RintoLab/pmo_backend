defmodule RintoPMO.EventBus.InboundWebhooks do
  @moduledoc "Manages trusted-intranet inbound webhook addresses."

  import Ecto.Query
  alias RintoPMO.EventBus.{Gitea, InboundWebhook, Routing}
  alias RintoPMO.Repo

  @spec list() :: [InboundWebhook.t()]
  def list do
    Repo.all(from w in InboundWebhook, order_by: [asc: w.inserted_at, asc: w.id])
  end

  def supported_events, do: Gitea.event_types()

  @spec create(map()) :: {:ok, InboundWebhook.t()} | {:error, :invalid_fields}
  def create(%{"name" => name} = attrs) when map_size(attrs) == 1 do
    with {:ok, name} <- Routing.name(name) do
      Repo.insert(%InboundWebhook{name: name})
    end
  end

  def create(_), do: {:error, :invalid_fields}

  @spec fetch(String.t()) :: {:ok, InboundWebhook.t()} | {:error, :not_found}
  def fetch(id) do
    with {:ok, id} <- Routing.cast_id(id) do
      case Repo.get(InboundWebhook, id) do
        nil -> {:error, :not_found}
        webhook -> {:ok, webhook}
      end
    end
  end
end
