defmodule RintoPMOWeb.NotifyControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias RintoPMO.{Notify, Repo}
  alias RintoPMO.Notify.{Bot, Vault}

  @moduletag :notify

  setup do
    key_file = Path.join(System.tmp_dir!(), "rinto-notify-web-#{Ecto.UUID.generate()}")
    File.write!(key_file, Base.encode64(:crypto.strong_rand_bytes(32)))
    File.chmod!(key_file, 0o600)
    previous = Application.get_env(:rinto_pmo, Notify, [])

    Application.put_env(:rinto_pmo, Notify,
      enabled: true,
      key_file: key_file,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    Req.Test.set_req_test_to_shared()

    on_exit(fn ->
      Application.put_env(:rinto_pmo, Notify, previous)
      File.rm!(key_file)
    end)

    :ok
  end

  test "internal backup can submit, replay or fetch a delivered Feishu receipt without a token" do
    {:ok, encrypted} = Vault.seal("fixture-secret", "http-bot")

    Repo.insert!(%Bot{
      app_id: "http-bot",
      name: "HTTP bot",
      secret: encrypted,
      brand: "feishu",
      open_id: "ou-backup",
      binding_version: 1,
      state: "ready",
      default: true
    })

    calls = start_supervised!({Agent, fn -> 0 end})

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/open-apis/auth/v3/tenant_access_token/internal" ->
          Req.Test.json(conn, %{code: 0, tenant_access_token: "fixture-token", expire: 3600})

        "/open-apis/im/v1/messages" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert %{"receive_id" => "ou-backup", "uuid" => uuid} = Jason.decode!(body)
          send(self(), {:feishu_attempt, uuid})

          case Agent.get_and_update(calls, fn count -> {count, count + 1} end) do
            0 -> conn |> Plug.Conn.put_status(429) |> Req.Test.json(%{})
            1 -> Req.Test.json(conn, %{code: 0, data: %{message_id: "om-http-fixture"}})
          end
      end
    end)

    body = %{
      source: "backup",
      event_id: "nightly-2026-11-29-failed",
      category: "backup.failed",
      urgency: "urgent",
      title: "夜间备份失败",
      body: "归档未完成，请检查备份任务。"
    }

    accepted = post_json("/notify", body)

    assert %{"id" => id, "status" => "queued", "duplicate" => false} =
             json_response(accepted, 202)

    assert [location] = get_resp_header(accepted, "location")
    assert location == "/notify/#{id}"
    assert %{failure: 1} = Oban.drain_queue(queue: :notify)

    assert %{
             "id" => ^id,
             "status" => "retry_wait",
             "attempts" => 1,
             "next_attempt_at" => next,
             "error_code" => "feishu_rate_limited"
           } = build_conn() |> get(location) |> json_response(200)

    assert {:ok, cutoff, 0} = DateTime.from_iso8601(next)
    assert %{success: 1} = Oban.drain_queue(queue: :notify, with_scheduled: cutoff)
    assert_received {:feishu_attempt, ^id}
    assert_received {:feishu_attempt, ^id}

    assert %{"id" => ^id, "status" => "sent", "attempts" => 2, "sent_at" => sent_at} =
             build_conn() |> get(location) |> json_response(200)

    assert is_binary(sent_at)
    assert %{"id" => ^id, "duplicate" => true} = post_json("/notify", body) |> json_response(200)
    assert %{success: 0} = Oban.drain_queue(queue: :notify, with_scheduled: true)
    assert Agent.get(calls, & &1) == 2

    assert %{"error" => %{"code" => "idempotency_conflict", "request_id" => request_id}} =
             post_json("/notify", %{body | body: "内容变更"}) |> json_response(409)

    assert is_binary(request_id)
  end

  test "uses the relay error envelope for malformed JSON, invalid fields and missing IDs" do
    assert %{"error" => %{"code" => "invalid_json"}} =
             build_conn()
             |> put_req_header("content-type", "application/json")
             |> post("/notify", "{")
             |> json_response(400)

    assert %{"error" => %{"code" => "invalid_fields"}} =
             post_json("/notify", %{agent_id: "unexpected"}) |> json_response(422)

    assert %{"error" => %{"code" => "not_found"}} =
             build_conn() |> get("/notify/missing") |> json_response(404)
  end

  test "registration is an authenticated admin action and returns display fields only", %{
    conn: conn
  } do
    assert build_conn() |> get("/api/v1/notify/bots") |> json_response(401)

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        device_code: "fixture-device-code",
        user_code: "TEST-0000",
        verification_uri: "https://open.feishu.cn/page/launcher",
        verification_uri_complete: "https://open.feishu.cn/page/launcher?user_code=TEST-0000",
        interval: 5,
        expires_in: 3600
      })
    end)

    log_level = Logger.level()

    {response, log} =
      try do
        Logger.configure(level: :debug)
        with_log(fn -> post_registration(conn) end)
      after
        Logger.configure(level: log_level)
      end

    refute log =~ "fixture-device-code"
    refute log =~ "TEST-0000"
    assert get_resp_header(response, "cache-control") == ["no-store"]

    assert %{
             "id" => id,
             "state" => "pending",
             "verification_url" => url,
             "poll_after" => poll_after,
             "expires_at" => expires_at
           } = json_response(response, 201)

    uri = URI.parse(url)
    assert %URI{scheme: "https", host: "open.feishu.cn", port: 443, path: "/page/launcher"} = uri
    assert %{"user_code" => "TEST-0000", "createOnly" => "true"} = URI.decode_query(uri.query)
    assert {:ok, poll_after, 0} = DateTime.from_iso8601(poll_after)
    assert {:ok, expires_at, 0} = DateTime.from_iso8601(expires_at)
    assert DateTime.diff(expires_at, poll_after) == 3595
    refute response.resp_body =~ "fixture-device-code"

    assert %{"id" => ^id, "state" => "pending", "verification_url" => ^url} =
             build_conn()
             |> authenticate()
             |> get("/api/v1/notify/registrations/#{id}")
             |> json_response(200)
  end

  test "registration rejects unverified verification URLs and upstream redirects" do
    for url <- [
          "http://open.feishu.cn/page/launcher?user_code=TEST-0000",
          "https://open.feishu.cn:8443/page/launcher?user_code=TEST-0000",
          "https://elsewhere.feishu.cn/page/launcher?user_code=TEST-0000",
          "https://open.larksuite.com/page/launcher?user_code=TEST-0000",
          "https://open.feishu.cn.example.test/page/launcher?user_code=TEST-0000",
          "https://user@open.feishu.cn/page/launcher?user_code=TEST-0000",
          "https://open.feishu.cn/page/launcher?user_code=TEST-0000#fragment",
          "https://open.feishu.cn/page/other?user_code=TEST-0000",
          "https://accounts.feishu.cn/page/other?user_code=TEST-0000",
          "https://open.feishu.cn/page/launcher"
        ] do
      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          device_code: "fixture-device-code",
          verification_uri_complete: url,
          interval: 5,
          expires_in: 3600
        })
      end)

      assert %{"error" => %{"code" => "registration_unavailable"}} =
               build_conn() |> authenticate() |> post_registration() |> json_response(503)
    end

    Req.Test.stub(__MODULE__, fn
      %{host: "accounts.feishu.cn"} = conn ->
        conn
        |> put_resp_header("location", "https://open.feishu.cn/page/launcher")
        |> send_resp(307, "")

      _conn ->
        flunk("registration must not follow the upstream redirect")
    end)

    assert %{"error" => %{"code" => "registration_unavailable"}} =
             build_conn() |> authenticate() |> post_registration() |> json_response(503)
  end

  defp post_registration(conn) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/notify/registrations", Jason.encode!(%{name: "本地通知"}))
  end

  defp post_json(path, body) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end
end
