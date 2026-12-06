defmodule RintoPMO.Notify.Binding do
  @moduledoc false

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{ApprovalListeners, BindingListener, Onboarding}
  alias RintoPMO.Repo

  @challenge_seconds 600

  def begin(id, version) do
    ApprovalListeners.paused(id, fn -> begin_challenge(id, version) end)
  end

  defp begin_challenge(id, version) do
    challenge_id = Ecto.UUID.generate()

    with {:ok, bot} <- reserve(id, version, challenge_id) do
      case launch(bot.id, version, challenge_id) do
        {:ok, _challenge} = result ->
          result

        {:error, _reason} = error ->
          close(bot.id, challenge_id)
          error
      end
    end
  end

  defp launch(id, version, challenge_id) do
    with {:ok, listener} <- BindingListener.start(id, challenge_id) do
      BindingListener.activate(listener, version)
    end
  end

  defp reserve(id, version, challenge_id) do
    Repo.transact(fn ->
      with {:ok, bot} <- Notify.lock_bot(id),
           :ok <- verify_version(bot, version),
           :ok <- ensure_idle(bot) do
        Notify.update(bot,
          challenge_id: challenge_id,
          challenge_digest: nil,
          challenge_expires_at: DateTime.add(Notify.now(), 12)
        )
      end
    end)
  end

  def ensure_idle(%{challenge_expires_at: nil}), do: :ok

  def ensure_idle(bot) do
    if DateTime.after?(bot.challenge_expires_at, Notify.now()) do
      {:error, :binding_in_progress}
    else
      :ok
    end
  end

  def activate(id, version, challenge_id) do
    code = :crypto.strong_rand_bytes(18) |> Base.url_encode64(padding: false)
    expires_at = DateTime.add(Notify.now(), @challenge_seconds)

    Repo.transact(fn ->
      with {:ok, bot} <- Notify.lock_bot(id),
           :ok <- verify_version(bot, version),
           :ok <- reserved?(bot, challenge_id),
           {:ok, _bot} <-
             Notify.update(bot,
               challenge_id: challenge_id,
               challenge_digest: digest(code),
               challenge_expires_at: expires_at
             ) do
        {:ok, %{code: code, expires_at: expires_at}}
      end
    end)
  end

  # Only called from the port that authenticated to Feishu as this bot.
  def accept(id, challenge_id, event) do
    Repo.transact(fn ->
      Notify.admission_lock!()

      with {:ok, bot} <- Notify.lock_bot(id),
           {:ok, tenant, open_id, code} <- valid_message(bot, event),
           :ok <- verify_challenge(bot, challenge_id, code),
           {:ok, updated} <- bind(bot, tenant, open_id),
           {:ok, _bot} <- Onboarding.enqueue_test(updated, Notify.now()) do
        {:ok, :bound}
      end
    end)
  end

  def close(id, challenge_id) do
    result = clear_reservation(id, challenge_id)
    ApprovalListeners.reconcile(id)
    result
  end

  defp clear_reservation(id, challenge_id) do
    Repo.transact(fn ->
      case Notify.lock_bot(id) do
        {:ok, %{challenge_id: ^challenge_id} = bot} ->
          Notify.update(bot,
            challenge_id: nil,
            challenge_digest: nil,
            challenge_expires_at: nil
          )

        _other ->
          {:ok, :idle}
      end
    end)
  end

  defp bind(bot, tenant, open_id) do
    Notify.update(bot,
      tenant_key: tenant,
      open_id: open_id,
      binding_version: bot.binding_version + 1,
      state: "testing",
      challenge_id: nil,
      challenge_digest: nil,
      challenge_expires_at: nil
    )
  end

  defp valid_message(bot, %{
         "app_id" => app_id,
         "tenant_key" => tenant,
         "sender_tenant" => tenant,
         "open_id" => open_id,
         "sender_type" => "user",
         "chat_type" => "p2p",
         "code" => code
       })
       when is_binary(tenant) and tenant != "" and is_binary(open_id) and open_id != "" and
              is_binary(code) and byte_size(code) <= 128 do
    if bot.app_id == app_id and bot.tenant_key in [nil, tenant] do
      {:ok, tenant, open_id, String.trim(code)}
    else
      {:error, :unrelated_message}
    end
  end

  defp valid_message(_bot, _event), do: {:error, :unrelated_message}

  defp verify_challenge(%{challenge_id: id, challenge_digest: digest} = bot, id, code)
       when is_binary(digest) do
    if DateTime.after?(bot.challenge_expires_at, Notify.now()) and
         Plug.Crypto.secure_compare(digest, digest(code)) do
      :ok
    else
      {:error, :invalid_challenge}
    end
  end

  defp verify_challenge(_bot, _id, _code), do: {:error, :invalid_challenge}

  defp reserved?(%{challenge_id: id} = bot, id) do
    if DateTime.after?(bot.challenge_expires_at, Notify.now()),
      do: :ok,
      else: {:error, :invalid_challenge}
  end

  defp reserved?(_bot, _id), do: {:error, :invalid_challenge}

  defp verify_version(%{binding_version: version}, version), do: :ok
  defp verify_version(_bot, _version), do: {:error, :stale_binding}

  defp digest(code), do: :crypto.hash(:sha256, code)
end
