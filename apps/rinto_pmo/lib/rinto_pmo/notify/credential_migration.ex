defmodule RintoPMO.Notify.CredentialMigration do
  @moduledoc """
  Offline conversion of Feishu bot and registration credentials. Both backends
  must be stopped. Only this command uses the old key, and it never returns
  credential bytes or changes bindings, targets, rules, or timestamps.
  """

  import Ecto.Query

  alias RintoPMO.Notify.{Bot, Registration}
  alias RintoPMO.Repo

  @type direction :: :to_plaintext | :to_legacy

  @spec run(direction(), Path.t() | nil) ::
          {:ok, %{bots: non_neg_integer(), registrations: non_neg_integer()}} | {:error, atom()}
  def run(direction, key_file) when direction in [:to_plaintext, :to_legacy] do
    plaintext? = direction == :to_plaintext

    Repo.transact(
      fn ->
        Repo.query!("LOCK TABLE notify_bots, notify_registrations IN SHARE ROW EXCLUSIVE MODE")

        bots =
          from(b in Bot, where: is_nil(b.deleted_at) and b.secret_plaintext != ^plaintext?)

        registrations =
          from(r in Registration,
            where: not is_nil(r.device_code) and r.device_code_plaintext != ^plaintext?
          )

        with {:ok, key} <- read_key(bots, registrations, key_file),
             {:ok, bot_count} <- convert_bots(bots, key, plaintext?),
             {:ok, session_count} <- convert_registrations(registrations, key, plaintext?),
             :ok <- verify(bots, registrations) do
          {:ok, %{bots: bot_count, registrations: session_count}}
        end
      end,
      timeout: :infinity
    )
  end

  defp read_key(bots, registrations, path) do
    if Repo.exists?(bots) or Repo.exists?(registrations) do
      with true <- is_binary(path),
           {:ok, %{type: :regular, mode: mode}} when Bitwise.band(mode, 0o077) == 0 <-
             File.stat(path),
           {:ok, contents} <- File.read(path),
           {:ok, <<key::binary-32>>} <- Base.decode64(String.trim(contents)) do
        {:ok, key}
      else
        _ -> {:error, :legacy_key_unavailable}
      end
    else
      {:ok, nil}
    end
  end

  defp convert_bots(query, key, plaintext?) do
    query
    |> select([b], {b.id, b.app_id, b.secret})
    |> Repo.all(log: false)
    |> convert(fn {id, purpose, stored} ->
      with {:ok, value} <- transform(stored, purpose, key, plaintext?) do
        Repo.update_all(
          from(b in Bot, where: b.id == ^id),
          [set: [secret: value, secret_plaintext: plaintext?]],
          log: false
        )
        |> updated()
      end
    end)
  end

  defp convert_registrations(query, key, plaintext?) do
    query
    |> select([r], {r.id, r.device_code})
    |> Repo.all(log: false)
    |> convert(fn {id, stored} ->
      with {:ok, value} <- transform(stored, "device_code", key, plaintext?) do
        Repo.update_all(
          from(r in Registration, where: r.id == ^id),
          [set: [device_code: value, device_code_plaintext: plaintext?]],
          log: false
        )
        |> updated()
      end
    end)
  end

  defp convert(rows, update) do
    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, count} ->
      case update.(row) do
        :ok -> {:cont, {:ok, count + 1}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp updated({1, _}), do: :ok
  defp updated(_), do: {:error, :credential_update_failed}

  defp verify(bots, registrations) do
    if Repo.exists?(bots) or Repo.exists?(registrations),
      do: {:error, :credential_update_failed},
      else: :ok
  end

  defp transform(<<iv::binary-12, tag::binary-16, ciphertext::binary>>, purpose, key, true) do
    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, aad(purpose), tag, false) do
      value when is_binary(value) and byte_size(value) > 0 -> {:ok, value}
      _ -> {:error, :invalid_legacy_credential}
    end
  end

  defp transform(value, purpose, key, false) when is_binary(value) and byte_size(value) > 0 do
    iv = :crypto.strong_rand_bytes(12)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, value, aad(purpose), 16, true)

    {:ok, iv <> tag <> ciphertext}
  end

  defp transform(_value, _purpose, _key, true), do: {:error, :invalid_legacy_credential}
  defp transform(_value, _purpose, _key, false), do: {:error, :invalid_plaintext_credential}

  defp aad(purpose), do: "rinto-pmo/notify/v1/" <> purpose
end
