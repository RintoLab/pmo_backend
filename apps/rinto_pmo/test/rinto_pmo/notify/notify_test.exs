defmodule RintoPMO.NotifyTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.EventBus.{Routing, Targets}
  alias RintoPMO.LegacyRelay
  alias RintoPMO.Notify

  alias RintoPMO.Notify.{
    Binding,
    Bot,
    Delivery,
    Dispatch,
    DispatchWorker,
    Onboarding,
    Vault
  }

  @moduletag :notify

  setup do
    key_file = Path.join(System.tmp_dir!(), "rinto-notify-#{Ecto.UUID.generate()}")
    File.write!(key_file, Base.encode64(:crypto.strong_rand_bytes(32)))
    File.chmod!(key_file, 0o600)
    clock = start_supervised!({Agent, fn -> DateTime.utc_now() end})
    previous = Application.get_env(:rinto_pmo, Notify, [])

    Application.put_env(:rinto_pmo, Notify,
      clock: fn -> Agent.get(clock, & &1) end,
      enabled: true,
      key_file: key_file,
      tenant_key: "tenant-fixture",
      link_origins: [{"business.example", 443}],
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    Req.Test.set_req_test_to_shared()

    on_exit(fn ->
      Application.put_env(:rinto_pmo, Notify, previous)
      File.rm!(key_file)
    end)

    %{clock: clock}
  end

  test "scans a CreateOnly session once, persists polling backoff and tests the application", %{
    clock: clock
  } do
    first = insert_bot("first-ready", "ou-first")
    {:ok, %{id: target}} = Targets.register(%{"channel" => "feishu", "bot_id" => first.id})

    {:ok, _} =
      Routing.create(%{
        "enabled" => true,
        "name" => "document rule",
        "events" => ["document.created"],
        "target_ids" => [target]
      })

    before = Routing.rules()
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/oauth/v1/app/registration" ->
          conn = Plug.Conn.fetch_query_params(conn)
          {:ok, form, conn} = Plug.Conn.read_body(conn)

          case URI.decode_query(form) do
            %{"action" => "begin", "request_user_info" => "open_id tenant_brand"} ->
              Req.Test.json(conn, %{
                device_code: "opaque-device",
                verification_uri_complete:
                  "https://accounts.feishu.cn/page/launcher?user_code=abc&redirect_uri=unused",
                interval: 5,
                expire_in: 30
              })

            %{"action" => "poll", "device_code" => "opaque-device"} ->
              send(test_pid, :poll)

              Req.Test.json(conn, %{error: "slow_down"})
          end

        _send_or_token ->
          feishu(conn, test_pid)
      end
    end)

    assert {:ok, session} = Onboarding.start_registration("PMO 通知")
    url = URI.parse(session.verification_url)
    query = URI.decode_query(url.query)
    assert %{"createOnly" => "true", "name" => "PMO 通知", "user_code" => "abc"} = query
    refute Map.has_key?(query, "redirect_uri")

    addons =
      query["addons"] |> Base.url_decode64!(padding: false) |> :zlib.gunzip() |> Jason.decode!()

    assert addons["scopes"]["tenant"] == ["im:message:send_as_bot"]
    refute session.device_code == "opaque-device"
    assert {:ok, ^session} = Onboarding.registration(session.id)
    assert :ok = Onboarding.poll(session.id)
    refute_received :poll

    advance(clock, 5)
    assert :ok = Onboarding.poll(session.id)
    assert_received :poll
    assert {:ok, %{interval: 10, poll_after: poll_after}} = Onboarding.registration(session.id)
    assert DateTime.diff(poll_after, Notify.now()) == 10

    Req.Test.stub(__MODULE__, fn
      %{request_path: "/oauth/v1/app/registration"} = conn ->
        send(test_pid, :poll)

        Req.Test.json(conn, %{
          client_id: "app-scan-fixture",
          client_secret: "encrypted-fixture-secret",
          user_info: %{open_id: "ou-scanner", tenant_brand: "feishu"}
        })

      conn ->
        feishu(conn, test_pid)
    end)

    advance(clock, 10)
    assert :ok = Onboarding.poll(session.id)
    assert_received :poll
    assert :ok = Onboarding.poll(session.id)
    refute_received :poll

    assert {:ok, %{state: "registered", bot_id: bot_id, device_code: nil, verification_url: nil}} =
             Onboarding.registration(session.id)

    assert {:ok, %{state: "testing", test_id: test_id, default: false, secret: ciphertext}} =
             Notify.bot(bot_id)

    refute ciphertext == "encrypted-fixture-secret"

    assert {:error, :bot_not_ready} =
             Targets.register(%{"channel" => "feishu", "bot_id" => bot_id})

    assert %{success: 1} = drain()

    assert_received {:message, "app-scan-fixture",
                     %{"receive_id" => "ou-scanner", "uuid" => ^test_id}}

    assert {:ok, %{status: "sent"}} = Notify.receipt(test_id)

    assert {:ok, %{bot_id: ^bot_id, id: second}} =
             Targets.register(%{"channel" => "feishu", "bot_id" => bot_id})

    refute target == second
    assert Notify.bot(first.id) == {:ok, first}
    assert Routing.rules() == before
  end

  test "registration denial and expiry are visible without creating bot records", %{clock: clock} do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, form, conn} = Plug.Conn.read_body(conn)

      case URI.decode_query(form) do
        %{"action" => "begin"} ->
          Req.Test.json(conn, %{
            device_code: "opaque-device",
            verification_uri_complete:
              "https://accounts.larksuite.com/page/launcher?user_code=abc",
            interval: 5,
            expire_in: 15
          })

        %{"action" => "poll"} ->
          conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{error: "access_denied"})
      end
    end)

    assert {:ok, denied} = Onboarding.start_registration("Denied")
    assert {:ok, expired} = Onboarding.start_registration("Expired")
    advance(clock, 5)
    assert :ok = Onboarding.poll(denied.id)
    assert {:ok, %{state: "denied", device_code: nil}} = Onboarding.registration(denied.id)
    advance(clock, 10)
    assert :ok = Onboarding.poll(expired.id)
    assert {:ok, %{state: "expired", device_code: nil}} = Onboarding.registration(expired.id)
    assert Notify.bots() == []
  end

  test "offers another delivery test after Feishu rejects the recipient availability" do
    bot = insert_bot("app-availability", "ou-scope")
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      feishu(conn, test_pid, fn conn ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{code: 230_013})
      end)
    end)

    assert {:ok, %{state: "testing", test_id: blocked_id}} = Onboarding.test_delivery(bot.id, 1)
    assert {:ok, %{test_id: ^blocked_id}} = Onboarding.test_delivery(bot.id, 1)
    assert %{success: 1} = drain()

    assert {:ok, %{state: "blocked", error_code: "feishu_recipient_unavailable"}} =
             Notify.bot(bot.id)

    assert {:error, :bot_not_ready} =
             Targets.register(%{"channel" => "feishu", "bot_id" => bot.id})

    Req.Test.stub(__MODULE__, &feishu(&1, test_pid))
    assert {:ok, %{state: "testing", test_id: new_id}} = Onboarding.test_delivery(bot.id, 1)
    refute blocked_id == new_id
    assert %{success: 1} = drain()
    assert {:ok, %{state: "ready", error_code: nil}} = Notify.bot(bot.id)
  end

  test "ready application selection, urgency ordering, card links and application-scoped open IDs",
       %{clock: clock} do
    first = insert_bot("app-first", "ou-first")
    second = insert_bot("app-second", "ou-second")
    assert {:ok, _bot} = LegacyRelay.set_default(first.id, 1)
    test_pid = self()
    Req.Test.stub(__MODULE__, &feishu(&1, test_pid))

    assert {:ok, {normal, false}} = LegacyRelay.submit(event("normal"))

    assert {:ok, {urgent, false}} =
             LegacyRelay.submit(
               Map.merge(event("urgent"), %{
                 "urgency" => "urgent",
                 "body" => "[文字](https://outside.example)",
                 "link" => %{
                   "label" => "原文",
                   "url" => "https://BUSINESS.example:443/backup#today"
                 }
               })
             )

    assert {:ok, _bot} = LegacyRelay.set_default(second.id, 1)
    assert {:ok, {%{id: id}, true}} = LegacyRelay.submit(event("normal"))
    assert id == normal.id
    advance(clock, 1)
    assert {:ok, {third, false}} = LegacyRelay.submit(event("third"))

    assert %{success: 1} = drain()

    assert_received {:message, "app-first",
                     %{"uuid" => uuid, "receive_id" => "ou-first", "content" => card}}

    assert uuid == urgent.id
    card = Jason.decode!(card)
    assert card["header"]["template"] == "red"
    assert [div, action] = card["elements"]
    assert div["text"] == %{"tag" => "plain_text", "content" => "[文字](https://outside.example)"}
    assert [%{"url" => "https://business.example/backup#today"}] = action["actions"]

    assert %{success: 1} = drain()
    assert_received {:message, "app-first", %{"uuid" => uuid, "content" => card}}
    assert uuid == normal.id
    assert [_div] = Jason.decode!(card)["elements"]

    assert %{success: 1} = drain()
    assert_received {:message, "app-second", %{"uuid" => uuid, "receive_id" => "ou-second"}}
    assert uuid == third.id
  end

  test "Oban retries the same job after Retry-After and sends using the original UUID" do
    insert_bot("app-retry", "ou-retry", true)
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      feishu(conn, test_pid, fn conn ->
        conn
        |> Plug.Conn.put_status(429)
        |> Plug.Conn.put_resp_header("retry-after", "120")
        |> Req.Test.json(%{})
      end)
    end)

    assert {:ok, {%{id: id, dispatch_job_id: job_id}, false}} = LegacyRelay.submit(event("retry"))
    before = DateTime.utc_now()
    assert %{failure: 1} = drain()
    assert_received {:message, "app-retry", %{"uuid" => ^id, "receive_id" => "ou-retry"}}

    assert %Oban.Job{state: "retryable", attempt: 1, scheduled_at: next} = job = job_for(id)
    assert job.id == job_id
    assert DateTime.compare(next, DateTime.add(before, 120)) in [:eq, :gt]

    assert {:ok,
            %{
              status: "retry_wait",
              attempts: 1,
              next_attempt_at: ^next,
              sent_at: nil,
              error_code: "feishu_rate_limited"
            }} = Notify.receipt(id)

    assert :ok = Dispatch.recover()
    assert {:ok, {%{id: ^id, next_attempt_at: ^next}, true}} = LegacyRelay.submit(event("retry"))
    assert %{success: 0, failure: 0} = drain(DateTime.add(next, -1, :microsecond))
    assert job_for(id) == job
    refute_received {:message, _, _}

    Req.Test.stub(__MODULE__, &feishu(&1, test_pid))
    assert %{success: 1} = drain(next)
    assert_received {:message, "app-retry", %{"uuid" => ^id, "receive_id" => "ou-retry"}}

    assert {:ok,
            %{
              status: "sent",
              error_code: nil,
              sent_at: %DateTime{},
              message_id: "om-fixture",
              attempts: 2,
              next_attempt_at: nil
            }} = Notify.receipt(id)

    assert %Oban.Job{id: ^job_id, state: "completed", attempt: 2} = job_for(id)
    assert_no_resend("retry", id)
  end

  test "five definite refusals exhaust the Oban job and settle the original receipt as failed" do
    insert_bot("app-exhausted", "ou-exhausted", true)
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      feishu(conn, test_pid, fn conn ->
        conn |> Plug.Conn.put_status(429) |> Req.Test.json(%{})
      end)
    end)

    assert {:ok, {%{id: id, dispatch_job_id: job_id}, false}} =
             LegacyRelay.submit(event("exhausted"))

    for attempt <- 1..4 do
      assert %{failure: 1} = drain(job_for(id).scheduled_at)

      assert_received {:message, "app-exhausted",
                       %{"uuid" => ^id, "receive_id" => "ou-exhausted"}}

      assert %Oban.Job{id: ^job_id, state: "retryable", attempt: ^attempt} = job_for(id)
      assert {:ok, %{status: "retry_wait", attempts: ^attempt}} = Notify.receipt(id)
    end

    assert %{discard: 1} = drain(job_for(id).scheduled_at)
    assert_received {:message, "app-exhausted", %{"uuid" => ^id, "receive_id" => "ou-exhausted"}}
    assert %Oban.Job{id: ^job_id, state: "discarded", attempt: 5} = job_for(id)

    assert {:ok,
            %{
              status: "failed",
              attempts: 5,
              error_code: "feishu_rate_limited",
              sent_at: nil,
              next_attempt_at: nil
            }} = Notify.receipt(id)

    assert_no_resend("exhausted", id)
  end

  test "does not resend an ambiguous delivery after the Feishu deduplication window", %{
    clock: clock
  } do
    insert_bot("app-unknown", "ou-unknown", true)
    test_pid = self()

    Req.Test.stub(
      __MODULE__,
      &feishu(&1, test_pid, fn conn -> Req.Test.transport_error(conn, :closed) end)
    )

    assert {:ok, {%{id: id, dispatch_job_id: job_id}, false}} =
             LegacyRelay.submit(event("unknown"))

    assert %{failure: 1} = drain()
    assert_received {:message, "app-unknown", %{"uuid" => ^id, "receive_id" => "ou-unknown"}}
    assert {:ok, %{status: "retry_wait", ambiguous: true}} = Notify.receipt(id)

    advance(clock, 45 * 60)
    assert %{success: 1} = drain(job_for(id).scheduled_at)
    assert %Oban.Job{id: ^job_id, state: "completed", attempt: 2} = job_for(id)

    assert {:ok,
            %{
              status: "unknown",
              attempts: 1,
              error_code: "retry_window_expired",
              sent_at: nil,
              next_attempt_at: nil
            }} = Notify.receipt(id)

    assert_no_resend("unknown", id)
  end

  test "still reports unknown when the last attempt is a definite rejection after an ambiguous send" do
    insert_bot("app-ambiguous-limit", "ou-ambiguous-limit", true)
    test_pid = self()

    Req.Test.stub(
      __MODULE__,
      &feishu(&1, test_pid, fn conn -> Req.Test.transport_error(conn, :closed) end)
    )

    assert {:ok, {%{id: id}, false}} = LegacyRelay.submit(event("ambiguous-limit"))
    assert %{failure: 1} = drain()

    Req.Test.stub(__MODULE__, fn conn ->
      feishu(conn, test_pid, fn conn ->
        conn |> Plug.Conn.put_status(429) |> Req.Test.json(%{})
      end)
    end)

    for _attempt <- 2..4 do
      assert %{failure: 1} = drain(job_for(id).scheduled_at)
    end

    assert %{discard: 1} = drain(job_for(id).scheduled_at)

    for _attempt <- 1..5 do
      assert_received {:message, "app-ambiguous-limit", %{"uuid" => ^id}}
    end

    assert {:ok,
            %{
              status: "unknown",
              attempts: 5,
              error_code: "feishu_rate_limited",
              ambiguous: true,
              next_attempt_at: nil
            }} = Notify.receipt(id)

    assert_no_resend("ambiguous-limit", id)
  end

  test "recovers an expired in-flight lease and keeps the original UUID and recipient", %{
    clock: clock
  } do
    insert_bot("app-recovery", "ou-recovery", true)
    test_pid = self()
    Req.Test.stub(__MODULE__, &feishu(&1, test_pid))

    assert {:ok, {delivery, false}} = LegacyRelay.submit(event("restart"))
    job = executing_job(delivery.id)

    abandon_lease(delivery, job)

    assert :ok = Dispatch.recover()
    assert job_for(delivery.id) == job
    refute_received {:message, _, _}

    advance(clock, 61)
    assert :ok = Dispatch.recover()
    assert :ok = Dispatch.recover()
    assert Repo.reload!(job).state == "cancelled"

    assert {:ok, %{status: "retry_wait", dispatch_job_id: replacement_id}} =
             Notify.receipt(delivery.id)

    assert replacement_id != job.id
    assert %{max_attempts: 4, state: "available"} = Repo.get!(Oban.Job, replacement_id)
    assert :ok = DispatchWorker.perform(job)
    refute_received {:message, _, _}

    assert %{success: 1} = drain()
    assert_received {:message, "app-recovery", %{"uuid" => uuid, "receive_id" => "ou-recovery"}}
    assert uuid == delivery.id
    assert {:ok, %{status: "sent", attempts: 2}} = Notify.receipt(uuid)
  end

  test "lease recovery does not replace a job already rescheduled by Oban", %{clock: clock} do
    insert_bot("app-timed-out", "ou-timed-out", true)
    test_pid = self()
    Req.Test.stub(__MODULE__, &feishu(&1, test_pid))

    assert {:ok, {%{id: id} = delivery, false}} = LegacyRelay.submit(event("timed-out"))
    job = executing_job(id)
    abandon_lease(delivery, job)

    # Model Oban acknowledging a timeout before the recovery sweep sees the lease.
    next = DateTime.add(DateTime.utc_now(), 180)

    job =
      job
      |> Ecto.Changeset.change(state: "retryable", scheduled_at: next)
      |> Repo.update!()

    advance(clock, 61)
    assert :ok = Dispatch.recover()
    assert %{success: 0} = drain(DateTime.add(next, -1, :microsecond))
    assert job_for(id) == job
    refute_received {:message, _, _}

    assert %{success: 1} = drain(next)
    assert_received {:message, "app-timed-out", %{"uuid" => ^id}}
    assert {:ok, %{status: "sent", attempts: 2, ambiguous: true}} = Notify.receipt(id)
  end

  test "refreshes a rejected tenant token once without changing the message UUID" do
    insert_bot("app-refresh", "ou-refresh", true)
    test_pid = self()
    exchanges = start_supervised!({Agent, fn -> 0 end}, id: :exchanges)

    Req.Test.stub(__MODULE__, fn
      %{request_path: "/open-apis/auth/v3/tenant_access_token/internal"} = conn ->
        counter = Agent.get_and_update(exchanges, fn count -> {count + 1, count + 1} end)

        Req.Test.json(conn, %{
          code: 0,
          tenant_access_token: "app-refresh-#{counter}",
          expire: 3600
        })

      conn ->
        feishu(conn, test_pid, fn conn ->
          conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{code: 99_991_663})
        end)
    end)

    assert {:ok, {delivery, false}} = LegacyRelay.submit(event("invalid-token"))
    assert %{success: 1} = drain()
    assert_received {:message, "app-refresh-1", %{"uuid" => uuid}}
    assert uuid == delivery.id
    assert_received {:message, "app-refresh-2", %{"uuid" => ^uuid}}
    refute_received {:message, _, _}
    assert Agent.get(exchanges, & &1) == 2

    assert {:ok, %{status: "failed", attempts: 2, error_code: "feishu_token_invalid"}} =
             Notify.receipt(uuid)
  end

  test "keeps the new worker result when an old worker returns after its lease", %{clock: clock} do
    insert_bot("app-stale-worker", "ou-owner", true)
    test_pid = self()
    assert {:ok, {delivery, false}} = LegacyRelay.submit(event("late-worker"))
    calls = start_supervised!({Agent, fn -> 0 end}, id: :calls)

    Req.Test.stub(__MODULE__, fn conn ->
      feishu(conn, test_pid, fn conn ->
        case Agent.get_and_update(calls, fn count -> {count, count + 1} end) do
          0 ->
            send(test_pid, {:first_sending, self()})

            receive do
              :finish_old_send -> Req.Test.json(conn, %{code: 0, data: %{message_id: "om-old"}})
            after
              2_000 -> flunk("The old send was not released")
            end

          1 ->
            Req.Test.json(conn, %{code: 0, data: %{message_id: "om-current"}})
        end
      end)
    end)

    job = executing_job(delivery.id)
    old_worker = Task.async(fn -> DispatchWorker.perform(job) end)
    assert_receive {:first_sending, old_pid}, 1_000
    assert {:snooze, 1} = DispatchWorker.perform(job)
    assert Agent.get(calls, & &1) == 1

    advance(clock, 61)
    assert :ok = Dispatch.recover()
    assert %{success: 1} = drain()
    send(old_pid, :finish_old_send)
    assert :ok = Task.await(old_worker)

    assert_received {:message, "app-stale-worker", %{"uuid" => uuid}}
    assert_received {:message, "app-stale-worker", %{"uuid" => ^uuid}}
    assert uuid == delivery.id
    assert {:ok, %{status: "sent", message_id: "om-current", attempts: 2}} = Notify.receipt(uuid)
  end

  test "rejects misleading origins and replays a receipt once an allowed origin has been removed" do
    insert_bot("app-link", "ou-link", true)

    for url <- [
          "http://business.example/task",
          "https://business.example.evil/task",
          "https://business.example@evil.example/task",
          "https://evil@business.example/task",
          "https://business.example:8443/task",
          "https://evil.example/#https://business.example"
        ] do
      attrs = Map.put(event("invalid"), "link", %{"label" => "原文", "url" => url})
      assert {:error, :invalid_link} = LegacyRelay.submit(attrs)
    end

    attrs =
      Map.put(event("valid"), "link", %{
        "label" => "原文",
        "url" => "https://BUSINESS.example:443/task"
      })

    assert {:ok, {accepted, false}} = LegacyRelay.submit(attrs)

    configuration = Application.get_env(:rinto_pmo, Notify)
    Application.put_env(:rinto_pmo, Notify, Keyword.put(configuration, :link_origins, []))

    attrs = Map.put(attrs, "link", %{"label" => "原文", "url" => "https://business.example/task"})
    assert {:ok, {%{id: id}, true}} = LegacyRelay.submit(attrs)
    assert id == accepted.id
    assert {:error, :invalid_link} = LegacyRelay.submit(%{attrs | "event_id" => "new"})
  end

  test "rebind consumes only a matching human single chat once, and settles revoked deliveries" do
    bot = insert_bot("app-bind", "ou-old", true)
    assert {:ok, {old, false}} = LegacyRelay.submit(event("old-binding"))
    assert {:ok, bot} = Onboarding.revoke_binding(bot.id, 1)
    challenge_id = Ecto.UUID.generate()

    assert {:ok, _bot} =
             Notify.update(bot,
               challenge_id: challenge_id,
               challenge_expires_at: DateTime.add(Notify.now(), 12)
             )

    assert {:ok, %{code: code}} = Binding.activate(bot.id, bot.binding_version, challenge_id)

    event = %{
      "app_id" => bot.app_id,
      "tenant_key" => "tenant-fixture",
      "sender_tenant" => "tenant-fixture",
      "open_id" => "ou-rebound",
      "sender_type" => "user",
      "chat_type" => "p2p",
      "code" => code
    }

    assert {:error, :unrelated_message} =
             Binding.accept(bot.id, challenge_id, %{event | "app_id" => "app-other"})

    assert {:error, :unrelated_message} =
             Binding.accept(bot.id, challenge_id, %{event | "sender_tenant" => "other-tenant"})

    assert {:error, :unrelated_message} =
             Binding.accept(bot.id, challenge_id, %{event | "chat_type" => "group"})

    assert {:error, :invalid_challenge} =
             Binding.accept(bot.id, challenge_id, %{event | "code" => "wrong"})

    assert {:ok, :bound} = Binding.accept(bot.id, challenge_id, event)
    assert {:error, :invalid_challenge} = Binding.accept(bot.id, challenge_id, event)

    test_pid = self()
    Req.Test.stub(__MODULE__, &feishu(&1, test_pid))
    assert %{success: 1} = drain()
    assert %{success: 1} = drain()
    assert {:ok, %{status: "failed", error_code: "binding_revoked"}} = Notify.receipt(old.id)
    assert_received {:message, "app-bind", %{"receive_id" => "ou-rebound"}}
    refute_received {:message, _, %{"receive_id" => "ou-old"}}
    assert {:ok, %{state: "ready", binding_version: 3, default: true}} = Notify.bot(bot.id)
  end

  test "helper unavailability leaves no active challenge" do
    bot = insert_bot("app-no-helper", nil)
    previous = Application.get_env(:rinto_pmo, Notify)

    Application.put_env(
      :rinto_pmo,
      Notify,
      Keyword.put(previous, :binding_script, "/no/such/notify-helper")
    )

    assert {:error, :binding_helper_unavailable} = Binding.begin(bot.id, 0)

    assert {:ok, %{challenge_id: nil, challenge_digest: nil, state: "needs_binding"}} =
             Notify.bot(bot.id)
  end

  test "purges old content without forgetting the original receipt or digest", %{clock: clock} do
    insert_bot("app-retention", "ou-retention", true)
    test_pid = self()
    Req.Test.stub(__MODULE__, &feishu(&1, test_pid))
    assert {:ok, {delivery, false}} = LegacyRelay.submit(event("old"))
    assert %{success: 1} = drain()
    advance(clock, 31 * 86_400)
    assert :ok = Dispatch.prune()

    assert %Delivery{payload: nil, message_id: nil, status: "sent"} =
             Repo.get!(Delivery, delivery.id)

    assert {:ok, {%{id: id}, true}} = LegacyRelay.submit(event("old"))
    assert id == delivery.id
  end

  defp feishu(conn, test_pid, response \\ &success/1) do
    conn = Plug.Parsers.call(conn, Plug.Parsers.init(parsers: [:json], json_decoder: Jason))

    case conn.request_path do
      "/open-apis/auth/v3/tenant_access_token/internal" ->
        app_id = conn.body_params["app_id"]
        assert is_binary(conn.body_params["app_secret"])
        Req.Test.json(conn, %{code: 0, tenant_access_token: app_id, expire: 3600})

      "/open-apis/im/v1/messages" ->
        assert ["Bearer " <> app_id] = Plug.Conn.get_req_header(conn, "authorization")
        send(test_pid, {:message, app_id, conn.body_params})
        response.(conn)
    end
  end

  defp success(conn), do: Req.Test.json(conn, %{code: 0, data: %{message_id: "om-fixture"}})

  defp insert_bot(app_id, open_id, default \\ false) do
    {:ok, secret} = Vault.seal("app-fixture-secret", app_id)

    Repo.insert!(%Bot{
      name: app_id,
      app_id: app_id,
      secret: secret,
      brand: "feishu",
      tenant_key: "tenant-fixture",
      open_id: open_id,
      binding_version: if(open_id, do: 1, else: 0),
      state: if(open_id, do: "ready", else: "needs_binding"),
      default: default
    })
  end

  defp event(id) do
    %{
      "source" => "backup",
      "event_id" => id,
      "category" => "backup.failed",
      "title" => "夜间备份失败",
      "body" => "归档未完成，请检查备份任务。"
    }
  end

  defp drain(scheduled \\ false) do
    Oban.drain_queue(queue: :notify, with_limit: 1, with_scheduled: scheduled)
  end

  defp job_for(id) do
    worker = Oban.Worker.to_string(DispatchWorker)
    Repo.one!(from j in Oban.Job, where: j.worker == ^worker and j.args["id"] == ^id)
  end

  defp executing_job(id) do
    id
    |> job_for()
    |> Ecto.Changeset.change(state: "executing", attempt: 1, attempted_at: DateTime.utc_now())
    |> Repo.update!()
  end

  defp abandon_lease(delivery, job) do
    assert {:ok, _abandoned} =
             Notify.update(delivery,
               status: "sending",
               attempts: 1,
               first_attempt_at: Notify.now(),
               in_flight: true,
               lease_id: Ecto.UUID.generate(),
               lease_attempt: job.attempt,
               lease_until: DateTime.add(Notify.now(), 60)
             )
  end

  defp assert_no_resend(event_id, id) do
    assert {:ok, {%{id: ^id}, true}} = LegacyRelay.submit(event(event_id))
    assert :ok = Dispatch.recover()
    assert %{success: 0, failure: 0, discard: 0} = drain(true)
    assert :ok = DispatchWorker.perform(job_for(id))
    refute_received {:message, _, _}
  end

  defp advance(clock, seconds), do: Agent.update(clock, &DateTime.add(&1, seconds))
end
