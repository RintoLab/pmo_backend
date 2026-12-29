defmodule RintoPMOWeb.PrototypePreview.RuntimeTest do
  use ExUnit.Case, async: false

  alias RintoPMOWeb.PrototypePreview.{Listener, Settings}

  @runtime Path.expand("../../../../../config/runtime.exs", __DIR__)
  @bind_ip "RINTO_PROTOTYPE_PREVIEW_BIND_IP"
  @origin "RINTO_PROTOTYPE_PREVIEW_ORIGIN"

  setup do
    env = %{
      "RINTO_ENV_DIR" => "",
      "DATABASE_URL" => "ecto://localhost/rinto_pmo_config_test",
      @origin => "https://preview.test",
      @bind_ip => "0.0.0.0",
      "RINTO_PROTOTYPE_FRAME_ORIGIN" => "https://app.pmo.test",
      "RINTO_PROTOTYPE_PREVIEW_PORT" => "4101",
      "PHX_HOST" => "api.pmo.test",
      "RINTO_S3_ENDPOINT" => "https://s3.example.test",
      "RINTO_S3_DOWNLOAD_ENDPOINT" => "",
      "RINTO_S3_BUCKET" => "test-bucket",
      "RINTO_S3_REGION" => "us-east-1",
      "RINTO_S3_ACCESS_KEY_ID" => "test-key",
      "RINTO_S3_SECRET_ACCESS_KEY" => "test-secret"
    }

    previous = Map.take(System.get_env(), ["RINTO_PROTOTYPE_DEV_INSTANCE" | Map.keys(env)])
    settings = Application.fetch_env(:rinto_pmo_web, Settings)

    on_exit(fn ->
      Enum.each(Map.keys(env), &System.delete_env/1)
      System.put_env(previous)

      case settings do
        :error -> Application.delete_env(:rinto_pmo_web, Settings)
        {:ok, config} -> Application.put_env(:rinto_pmo_web, Settings, config)
      end
    end)

    System.delete_env("RINTO_PROTOTYPE_DEV_INSTANCE")
    System.put_env(env)
  end

  test "the configured address reaches Bandit when preview is enabled" do
    for {value, expected} <- [{"0.0.0.0", {0, 0, 0, 0}}, {"::1", {0, 0, 0, 0, 0, 0, 0, 1}}] do
      System.put_env(@bind_ip, value)
      Application.put_env(:rinto_pmo_web, Settings, runtime_settings())
      assert [{Bandit, options}] = Listener.children()
      assert options[:ip] == expected
      assert options[:port] == 4101
    end
  end

  test "an invalid bind address fails at startup only when preview is enabled" do
    System.put_env(@bind_ip, "not-an-ip")
    Application.put_env(:rinto_pmo_web, Settings, runtime_settings())

    assert_raise RuntimeError, "#{@bind_ip} must be a valid IP address", &Listener.children/0

    System.put_env(@origin, "")
    assert runtime_settings() == nil
    System.delete_env(@origin)
    assert runtime_settings() == nil
  end

  test "a development instance still binds to its preview interface, not the configured IP" do
    ip = {192, 0, 2, 35}
    lookup = :inet_db.res_option(:lookup)

    on_exit(fn ->
      :inet_db.set_lookup(lookup)
      :inet_db.del_host(ip)
    end)

    :ok = :inet_db.add_host(ip, [~c"preview-sample"])
    :ok = :inet_db.set_lookup([:file | lookup])

    settings =
      Settings.build!(
        origin: "https://sample-preview.dev.kenton.wang",
        frame_origin: "https://sample.dev.kenton.wang",
        api_host: "sample.dev.kenton.wang",
        port: 4101,
        dev_instance: "sample",
        bind_ip: "0.0.0.0"
      )

    assert Settings.bind_ip!(settings) == ip
  end

  defp runtime_settings do
    @runtime
    |> Config.Reader.read!(env: :dev)
    |> get_in([:rinto_pmo_web, Settings])
  end
end
