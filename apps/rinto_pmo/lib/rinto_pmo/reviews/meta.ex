defmodule RintoPMO.Reviews.Meta do
  @moduledoc "A JSON value for selecting reviews across agent sessions, stored as JSONB."
  use Ecto.Type

  @impl true
  def type, do: :map

  @impl true
  def cast(value) do
    if valid?(value), do: {:ok, value}, else: :error
  end

  @impl true
  def load(value), do: {:ok, value}

  @impl true
  def dump(value), do: cast(value)

  defp valid?(value) when is_nil(value) or is_boolean(value) or is_number(value), do: true

  # PostgreSQL JSONB cannot represent a zero byte, even when JSON escapes it.
  defp valid?(value) when is_binary(value),
    do: String.valid?(value) and not String.contains?(value, <<0>>)

  defp valid?(value) when is_list(value), do: valid_list?(value)

  defp valid?(value) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, item} -> is_binary(key) and valid?(key) and valid?(item) end)
  end

  defp valid?(_value), do: false

  defp valid_list?([]), do: true
  defp valid_list?([head | tail]), do: valid?(head) and valid_list?(tail)
  defp valid_list?(_value), do: false
end
