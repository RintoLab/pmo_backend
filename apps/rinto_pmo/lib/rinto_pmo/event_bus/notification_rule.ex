defmodule RintoPMO.EventBus.NotificationRule do
  @moduledoc "Named user rule. Bus.Rule rows represent its event × target selections."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "notification_rules" do
    field :name, :string
    field :enabled, :boolean
    has_many :selections, RintoPMO.EventBus.Rule, foreign_key: :rule_id
  end
end
