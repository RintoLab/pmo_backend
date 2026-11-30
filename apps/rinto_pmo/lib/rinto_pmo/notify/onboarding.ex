defmodule RintoPMO.Notify.Onboarding do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Binding, Bot, Feishu, Payload, Registration, RegistrationWorker, Vault}
  alias RintoPMO.Repo

  @poll_lease 20

  def start_registration(name) do
    if Payload.text?(name, 60) do
      start_session(String.trim(name))
    else
      {:error, :invalid_fields}
    end
  end

  defp start_session(name) do
    with true <- Vault.configured?(),
         {:ok, code, url, interval, ttl} <- Feishu.begin_registration(name),
         {:ok, device_code} <- Vault.seal(code, "device_code") do
      store_session(name, device_code, url, interval, ttl)
    else
      false -> {:error, :credentials_unavailable}
      {:error, _reason} = error -> error
    end
  end

  defp store_session(name, device_code, url, interval, ttl) do
    now = Notify.now()
    expires_at = DateTime.add(now, ttl)

    session = %Registration{
      name: name,
      state: "pending",
      brand: "feishu",
      device_code: device_code,
      verification_url: url,
      expires_at: expires_at,
      interval: interval,
      poll_after: earliest(expires_at, DateTime.add(now, interval))
    }

    Repo.transact(fn ->
      # The verification URL contains a user code; do not log the insert parameters.
      with {:ok, session} <- Repo.insert(session, log: false),
           {:ok, _job} <- enqueue(session) do
        {:ok, session}
      end
    end)
  end

  def registration(id) do
    with {:ok, session} <- Notify.fetch(Registration, id) do
      if session.state == "pending" and not DateTime.after?(session.expires_at, Notify.now()) do
        {:ok, %{session | state: "expired", error_code: "registration_expired"}}
      else
        {:ok, session}
      end
    end
  end

  def poll(id) do
    case Repo.transact(fn -> claim_poll(id) end) do
      {:ok, :idle} -> :ok
      {:ok, session} -> poll_feishu(session)
      {:error, _reason} -> {:error, :registration_unavailable}
    end
  end

  defp claim_poll(id) do
    case Repo.one(from s in Registration, where: s.id == ^id, lock: "FOR UPDATE") do
      %Registration{state: "pending"} = session -> claim_pending(session, Notify.now())
      _closed -> {:ok, :idle}
    end
  end

  defp claim_pending(session, now) do
    cond do
      not DateTime.after?(session.expires_at, now) ->
        with {:ok, _session} <- close_session(session, "registration_expired"), do: {:ok, :idle}

      DateTime.after?(session.poll_after, now) ->
        {:ok, :idle}

      true ->
        Notify.update(session,
          poll_after: DateTime.add(now, @poll_lease),
          poll_token: Ecto.UUID.generate()
        )
    end
  end

  defp poll_feishu(session) do
    result =
      case Vault.open(session.device_code, "device_code") do
        {:ok, code} -> Feishu.poll_registration(session.brand, code)
        {:error, _reason} -> {:error, "credentials_unavailable"}
      end

    case Repo.transact(fn -> apply_poll(session, result) end) do
      {:ok, _updated} -> :ok
      {:error, _reason} -> {:error, :registration_unavailable}
    end
  end

  defp apply_poll(session, result) do
    case Repo.one(
           from s in Registration,
             where: s.id == ^session.id and s.poll_token == ^session.poll_token,
             lock: "FOR UPDATE"
         ) do
      nil -> {:ok, :idle}
      stored -> persist_poll(stored, result)
    end
  end

  defp persist_poll(session, {:registered, app_id, secret, info}) do
    with {:ok, encrypted} <- Vault.seal(secret, app_id),
         {:ok, bot} <- insert_bot(session, app_id, encrypted, info),
         {:ok, _bot} <- start_initial_test(bot) do
      Notify.update(session,
        bot_id: bot.id,
        state: "registered",
        device_code: nil,
        verification_url: nil,
        poll_token: nil
      )
    else
      {:error, %Ecto.Changeset{errors: [app_id: _constraint]}} ->
        close_session(session, "app_already_registered")

      {:error, _reason} = error ->
        error
    end
  end

  defp persist_poll(session, {:error, code}), do: close_session(session, code)

  defp persist_poll(session, result) when result in [:pending, :slow_down, :switch_to_lark] do
    now = Notify.now()
    interval = session.interval + if(result == :slow_down, do: 5, else: 0)
    delay = if result == :switch_to_lark, do: 0, else: interval
    brand = if result == :switch_to_lark, do: "lark", else: session.brand

    with {:ok, updated} <-
           Notify.update(session,
             brand: brand,
             interval: interval,
             poll_after: earliest(session.expires_at, DateTime.add(now, delay)),
             poll_token: nil
           ),
         {:ok, _job} <- enqueue(updated) do
      {:ok, updated}
    end
  end

  defp close_session(session, code) do
    state =
      case code do
        "registration_denied" -> "denied"
        "registration_expired" -> "expired"
        _unavailable -> "failed"
      end

    Notify.update(session,
      state: state,
      error_code: code,
      device_code: nil,
      verification_url: nil,
      poll_token: nil
    )
  end

  defp insert_bot(session, app_id, encrypted, info) do
    expected_tenant = Notify.config(:tenant_key)
    reported_tenant = nonempty(info["tenant_key"])
    expected_email = Notify.config(:operator_email)
    reported_email = nonempty(info["email"])

    open_id =
      if compatible?(expected_tenant, reported_tenant) and
           compatible?(expected_email, reported_email) do
        nonempty(info["open_id"])
      end

    %Bot{
      name: session.name,
      app_id: app_id,
      secret: encrypted,
      brand: session.brand,
      tenant_key: expected_tenant || reported_tenant,
      open_id: open_id,
      binding_version: if(open_id, do: 1, else: 0),
      state: if(open_id, do: "testing", else: "needs_binding")
    }
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:app_id)
    |> Repo.insert(mode: :savepoint)
  end

  defp compatible?(expected, reported),
    do: is_nil(expected) or is_nil(reported) or expected == reported

  defp start_initial_test(%Bot{open_id: nil} = bot), do: {:ok, bot}
  defp start_initial_test(bot), do: enqueue_test(bot, Notify.now())

  def test_delivery(id, version) do
    Repo.transact(fn ->
      with {:ok, bot} <- Notify.lock_bot(id),
           :ok <- check_test_candidate(bot, version) do
        keep_or_enqueue_test(bot)
      end
    end)
  end

  defp keep_or_enqueue_test(%Bot{state: "testing", test_id: id} = bot) when is_binary(id),
    do: {:ok, bot}

  defp keep_or_enqueue_test(bot), do: enqueue_test(bot, Notify.now())

  def revoke_binding(id, version) do
    Repo.transact(fn ->
      Notify.admission_lock!()

      with {:ok, bot} <- Notify.lock_bot(id),
           true <- bot.binding_version == version,
           :ok <- Binding.ensure_idle(bot) do
        Notify.update(bot,
          open_id: nil,
          binding_version: bot.binding_version + 1,
          state: "needs_binding",
          test_id: nil,
          error_code: nil,
          challenge_id: nil,
          challenge_digest: nil,
          challenge_expires_at: nil
        )
      else
        false -> {:error, :stale_binding}
        {:error, _reason} = error -> error
      end
    end)
  end

  def enqueue_test(bot, now) do
    payload = %{
      "title" => "PMO 飞书通知测试",
      "body" => "这条私信用于核对通知机器人和收件人。",
      "urgency" => "normal",
      "link" => nil
    }

    with {:ok, delivery} <-
           Notify.insert_delivery(bot, %{kind: "test", payload: payload, priority: 0}, now) do
      Notify.update(bot, state: "testing", test_id: delivery.id, error_code: nil)
    end
  end

  defp check_test_candidate(%Bot{binding_version: version, open_id: id}, version)
       when is_binary(id),
       do: :ok

  defp check_test_candidate(_bot, _version), do: {:error, :bot_not_ready}

  def recover do
    now = Notify.now()

    from(session in Registration,
      where: session.state == "pending" and session.poll_after <= ^now,
      order_by: [asc: session.poll_after],
      limit: 50
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn session, :ok ->
      case enqueue(session) do
        {:ok, _job} -> {:cont, :ok}
        {:error, _reason} -> {:halt, {:error, :registration_unavailable}}
      end
    end)
  end

  defp enqueue(session) do
    Oban.insert(RegistrationWorker.new(%{id: session.id}, scheduled_at: session.poll_after))
  end

  defp earliest(first, second), do: if(DateTime.before?(first, second), do: first, else: second)
  defp nonempty(value) when is_binary(value) and value != "", do: value
  defp nonempty(_value), do: nil
end
