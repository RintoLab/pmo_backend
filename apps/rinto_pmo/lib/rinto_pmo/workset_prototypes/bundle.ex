defmodule RintoPMO.WorksetPrototypes.Bundle do
  @moduledoc false

  @max_files 200
  @max_file_bytes 2 * 1024 * 1024
  @max_bytes 5 * 1024 * 1024
  @reserved ["%", "?", "#", ":", "\\", <<0>>]

  defstruct assets: [], count: 0, byte_size: 0

  @type t :: %__MODULE__{
          assets: [%{path: String.t(), bytes: binary()}],
          count: non_neg_integer(),
          byte_size: non_neg_integer()
        }

  @spec decode(term()) :: {:ok, t()} | {:error, :prototype_too_large | :invalid_prototype_bundle}
  def decode(files) when is_list(files) and files != [] do
    Enum.reduce_while(files, {:ok, %__MODULE__{}}, fn file, {:ok, bundle} ->
      case add_file(bundle, file) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  def decode(_files), do: {:error, :invalid_prototype_bundle}

  def within_limits?(count, bytes), do: count <= @max_files and bytes <= @max_bytes

  defp add_file(bundle, %{"path" => path, "content_base64" => encoded})
       when is_binary(encoded) do
    with true <- valid_path?(path),
         {:ok, bytes} <- decode_bytes(encoded),
         false <- Enum.any?(bundle.assets, &(&1.path == path)),
         :ok <- check_limit(bundle, bytes) do
      {:ok,
       %__MODULE__{
         assets: [%{path: path, bytes: bytes} | bundle.assets],
         count: bundle.count + 1,
         byte_size: bundle.byte_size + byte_size(bytes)
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_prototype_bundle}
    end
  end

  defp add_file(_bundle, _file), do: {:error, :invalid_prototype_bundle}

  defp decode_bytes(encoded) when byte_size(encoded) <= div(@max_file_bytes + 2, 3) * 4 do
    case Base.decode64(encoded) do
      {:ok, bytes} when byte_size(bytes) <= @max_file_bytes -> {:ok, bytes}
      {:ok, _} -> {:error, :prototype_too_large}
      :error -> {:error, :invalid_prototype_bundle}
    end
  end

  defp decode_bytes(_encoded), do: {:error, :prototype_too_large}

  defp check_limit(bundle, bytes) do
    if within_limits?(bundle.count + 1, bundle.byte_size + byte_size(bytes)),
      do: :ok,
      else: {:error, :prototype_too_large}
  end

  def html_path?(path), do: valid_path?(path) and extension(path) in [".html", ".htm"]

  def valid_path?(path) when is_binary(path) and byte_size(path) in 1..512 do
    String.valid?(path) and
      not String.contains?(path, @reserved) and
      not Regex.match?(~r/[\x00-\x1f\x7f]/, path) and
      Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."]))
  end

  def valid_path?(_path), do: false

  def extension(path), do: path |> Path.extname() |> String.downcase()
end
