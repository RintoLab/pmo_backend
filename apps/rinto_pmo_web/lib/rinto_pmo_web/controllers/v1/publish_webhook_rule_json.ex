defmodule RintoPMOWeb.V1.PublishWebhookRuleJSON do
  @moduledoc false

  def index(%{rules: rules}), do: %{data: Enum.map(rules, &data/1)}

  def show(%{rule: rule}), do: %{data: data(rule)}

  defp data(rule) do
    Map.take(rule, [
      :id,
      :name,
      :enabled,
      :scope,
      :project_id,
      :destination_host,
      :inserted_at,
      :updated_at
    ])
  end
end
