defmodule RintoPMO.EventBus.InboundWebhooks do
  @moduledoc "Creates and resolves trusted-intranet inbound webhook addresses."

  alias RintoPMO.EventBus.{InboundWebhook, Routing}
  alias RintoPMO.Repo

  @spec create(map()) :: {:ok, InboundWebhook.t()} | {:error, :invalid_fields}
  def create(%{"source" => "gitea"} = attrs) when map_size(attrs) == 1 do
    Repo.insert(%InboundWebhook{source: "gitea"})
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
