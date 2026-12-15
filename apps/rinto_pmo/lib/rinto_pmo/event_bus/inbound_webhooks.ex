defmodule RintoPMO.EventBus.InboundWebhooks do
  @moduledoc "Manages trusted-intranet inbound webhook addresses."

  import Ecto.Query
  alias RintoPMO.EventBus.{Gitea, InboundWebhook, Receipt, Routing, Rule}
  alias RintoPMO.Repo

  @spec list() :: [InboundWebhook.t()]
  def list do
    Repo.all(from w in InboundWebhook, order_by: [asc: w.inserted_at, asc: w.id])
  end

  def supported_events, do: Gitea.event_types() ++ ["agent.notification"]

  @spec create(map()) :: {:ok, InboundWebhook.t()} | {:error, :invalid_fields}
  def create(%{"name" => name} = attrs) when map_size(attrs) == 1 do
    with {:ok, name} <- Routing.name(name) do
      Repo.insert(%InboundWebhook{name: name})
    end
  end

  def create(_), do: {:error, :invalid_fields}

  @spec delete(String.t()) ::
          {:ok, :deleted} | {:error, :not_found | {:notification_in_use, map()}}
  def delete(id) do
    with {:ok, id} <- Routing.cast_id(id), do: Repo.transact(fn -> delete_locked(id) end)
  end

  defp delete_locked(id) do
    with {:ok, webhook} <- fetch_one(from w in by_id(id), lock: "FOR UPDATE") do
      selections = Repo.aggregate(from(r in Rule, where: r.inbound_webhook_id == ^id), :count)
      receipts = Repo.aggregate(from(r in Receipt, where: r.inbound_webhook_id == ^id), :count)

      if selections == 0 and receipts == 0 do
        Repo.delete!(webhook)
        {:ok, :deleted}
      else
        blockers = %{rule_selections: selections, receipts: receipts}
        {:error, {:notification_in_use, %{blockers: blockers}}}
      end
    end
  end

  @spec fetch(String.t()) :: {:ok, InboundWebhook.t()} | {:error, :not_found}
  def fetch(id) do
    with {:ok, id} <- Routing.cast_id(id),
         do: fetch_one(by_id(id))
  end

  @doc false
  # Admission rechecks existence on the transaction that inserts the receipt.
  def lock_for_admission(id), do: fetch_one(from w in by_id(id), lock: "FOR KEY SHARE")

  defp by_id(id), do: from(w in InboundWebhook, where: w.id == ^id)

  defp fetch_one(query) do
    case Repo.one(query) do
      nil -> {:error, :not_found}
      webhook -> {:ok, webhook}
    end
  end
end
