defmodule RintoPMOWeb.NotifyControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.{Notify, Repo}
  alias RintoPMO.Notify.{Bot, DispatchWorker, Vault}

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

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/open-apis/auth/v3/tenant_access_token/internal" ->
          Req.Test.json(conn, %{code: 0, tenant_access_token: "fixture-token", expire: 3600})

        "/open-apis/im/v1/messages" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert %{"receive_id" => "ou-backup"} = Jason.decode!(body)
          Req.Test.json(conn, %{code: 0, data: %{message_id: "om-http-fixture"}})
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
    assert :ok = Oban.Testing.perform_job(DispatchWorker, %{id: id}, repo: Repo)

    assert %{"id" => ^id, "status" => "sent", "attempts" => 1, "sent_at" => sent_at} =
             build_conn() |> get(location) |> json_response(200)

    assert is_binary(sent_at)
    assert %{"id" => ^id, "duplicate" => true} = post_json("/notify", body) |> json_response(200)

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
        device_code: "private-device-code",
        verification_uri_complete: "https://accounts.feishu.cn/register?user_code=abc",
        interval: 5,
        expire_in: 30
      })
    end)

    response =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/notify/registrations", Jason.encode!(%{name: "本地通知"}))

    assert get_resp_header(response, "cache-control") == ["no-store"]

    assert %{"id" => id, "state" => "pending", "verification_url" => url} =
             json_response(response, 201)

    assert url =~ "createOnly=true"
    refute response.resp_body =~ "private-device-code"

    assert %{"id" => ^id, "state" => "pending", "verification_url" => ^url} =
             build_conn()
             |> authenticate()
             |> get("/api/v1/notify/registrations/#{id}")
             |> json_response(200)
  end

  defp post_json(path, body) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end
end
