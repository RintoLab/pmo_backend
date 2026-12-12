defmodule RintoPMO.Properties.Input do
  @moduledoc false

  def create(attrs) do
    with :ok <- fields(attrs, ~w(name value_type options)),
         "multi_select" <- Map.get(attrs, "value_type", "multi_select"),
         {:ok, name} <- text(attrs["name"], 128),
         {:ok, options} <- options(Map.get(attrs, "options", []), :create) do
      {:ok, %{name: name, options: options}}
    else
      _ -> {:error, :validation_error}
    end
  end

  def update(attrs) do
    with :ok <- fields(attrs, ~w(name expected_lock_version options)),
         version when is_integer(version) and version >= 1 <- attrs["expected_lock_version"],
         true <- Map.has_key?(attrs, "name") or Map.has_key?(attrs, "options"),
         {:ok, changes} <- changes(attrs) do
      {:ok, Map.put(changes, :expected_lock_version, version)}
    else
      _ -> {:error, :validation_error}
    end
  end

  defp changes(attrs) do
    with {:ok, name} <- optional_name(attrs),
         {:ok, options} <- optional_options(attrs) do
      {:ok, %{name: name, options: options}}
    end
  end

  def optional_name(%{"name" => name}), do: text(name, 128)
  def optional_name(_), do: {:ok, nil}

  defp optional_options(%{"options" => options}), do: options(options, :update)
  defp optional_options(_), do: {:ok, nil}

  defp fields(attrs, allowed) when is_map(attrs) do
    if Map.keys(attrs) -- allowed == [], do: :ok, else: :error
  end

  defp fields(_, _), do: :error

  def uuid(id) when is_binary(id) and byte_size(id) == 36, do: Ecto.UUID.cast(id)
  def uuid(_), do: :error

  defp text(raw, max) when is_binary(raw) do
    with true <- String.valid?(raw) and not String.contains?(raw, <<0>>),
         value = String.trim(raw),
         true <- byte_size(value) in 1..max do
      {:ok, value}
    else
      _ -> {:error, :validation_error}
    end
  end

  defp text(_, _), do: {:error, :validation_error}

  defp options(rows, mode) when is_list(rows) do
    rows
    |> Enum.reduce_while([], fn row, acc ->
      with :ok <- fields(row, ~w(id value)),
           {:ok, id} <- option_id(row, mode),
           {:ok, value} <- text(row["value"], 256) do
        {:cont, [%{id: id, value: value} | acc]}
      else
        _ -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      items -> {:ok, Enum.reverse(items)}
    end
  end

  defp options(_, _), do: :error

  defp option_id(%{"id" => _}, :create), do: :error
  defp option_id(%{"id" => id}, :update), do: uuid(id)
  defp option_id(_, _), do: {:ok, nil}
end
