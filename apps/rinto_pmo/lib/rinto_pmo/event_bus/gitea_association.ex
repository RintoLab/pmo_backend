defmodule RintoPMO.EventBus.GiteaAssociation do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Query
  alias RintoPMO.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_gitea_cards" do
    field :inbound_webhook_id, :binary_id
    field :repository, :string
    field :run_id, :decimal
    field :run_attempt, :decimal
    field :rule_scope, :binary_id
    field :target_version_id, :binary_id
    field :start_delivery_id, :binary_id
    field :complete_delivery_id, :binary_id
    field :message_id, :string
    field :terminal_mode, :string
    field :terminal_context, :map
  end

  def lock(receipt, delivery) do
    key = [
      inbound_webhook_id: receipt.inbound_webhook_id,
      repository: receipt.payload["repository"],
      run_id: Decimal.new(receipt.payload["run_id"]),
      run_attempt: Decimal.new(receipt.payload["run_attempt"]),
      target_version_id: delivery.target_id
    ]

    # All decisions for a key serialize here. A nil scope is the legacy bucket.
    Repo.insert!(struct!(__MODULE__, [rule_scope: delivery.rule_id] ++ key),
      on_conflict: :nothing
    )

    scope = scope(delivery.rule_id)
    Repo.one!(from c in __MODULE__, where: ^key, where: ^scope, lock: "FOR UPDATE")
  end

  defp scope(nil), do: dynamic([c], is_nil(c.rule_scope))
  defp scope(rule_id), do: dynamic([c], c.rule_scope == ^rule_id)
end
