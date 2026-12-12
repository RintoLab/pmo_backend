defmodule RintoPMO.PropertyFixture do
  @moduledoc false
  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.Properties
  alias RintoPMO.Properties.Text

  def label(name, value) do
    {:ok, name, value} = Text.filters(name, value)
    audit = %{actor_id: UUIDv7.generate(), channel: "test"}

    case Properties.list(%{"name" => name}) do
      {:ok, []} ->
        {:ok, _} =
          Properties.create_property(%{"name" => name, "options" => [%{"value" => value}]}, audit)

      {:ok, [key]} ->
        unless Enum.any?(key.options, &(&1.value == value)) do
          options = Enum.map(key.options, &%{"value" => &1.value, "id" => &1.id})

          {:ok, _} =
            Properties.update_property(
              key.id,
              %{
                "expected_lock_version" => key.lock_version,
                "options" => options ++ [%{"value" => value}]
              },
              audit
            )
        end
    end

    [label] = Labels.list(name, value)
    {:ok, label}
  end
end
