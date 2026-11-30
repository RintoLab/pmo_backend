defmodule RintoPMO.Notify.Vault do
  @moduledoc false

  @aad "rinto-pmo/notify/v1"

  def configured?, do: match?({:ok, _key}, key())

  def seal(value, purpose) do
    with {:ok, key} <- key() do
      iv = :crypto.strong_rand_bytes(12)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, value, aad(purpose), 16, true)

      {:ok, <<iv::binary, tag::binary, ciphertext::binary>>}
    end
  end

  def open(<<iv::binary-12, tag::binary-16, ciphertext::binary>>, purpose) do
    with {:ok, key} <- key(),
         value when is_binary(value) <-
           :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             key,
             iv,
             ciphertext,
             aad(purpose),
             tag,
             false
           ) do
      {:ok, value}
    else
      _unavailable -> {:error, :credentials_unavailable}
    end
  end

  defp aad(purpose), do: @aad <> "/" <> purpose

  defp key do
    with path when is_binary(path) <- RintoPMO.Notify.config(:key_file),
         {:ok, %{type: :regular, mode: mode}} when Bitwise.band(mode, 0o077) == 0 <-
           File.stat(path),
         {:ok, contents} <- File.read(path),
         {:ok, <<key::binary-32>>} <- Base.decode64(String.trim(contents)) do
      {:ok, key}
    else
      _missing -> {:error, :credentials_unavailable}
    end
  end
end
