defmodule RintoPMO.Attachments.RuntimeConfigTest do
  use ExUnit.Case, async: false

  alias RintoPMO.Attachments.Storage

  @runtime Path.expand("../../../../../config/runtime.exs", __DIR__)

  setup do
    env = %{
      "RINTO_S3_ENDPOINT" => "https://s3.example.test",
      "RINTO_S3_DOWNLOAD_ENDPOINT" => "",
      "RINTO_S3_REGION" => "us-east-1",
      "RINTO_S3_BUCKET" => "test-bucket",
      "RINTO_S3_ACCESS_KEY_ID" => "test-key",
      "RINTO_S3_SECRET_ACCESS_KEY" => "test-secret",
      "DATABASE_URL" => "ecto://localhost/rinto_pmo_config_test",
      "SECRET_KEY_BASE" => String.duplicate("a", 64),
      "PORT" => "4000",
      "POOL_SIZE" => "10",
      "RINTO_FRONTEND_ORIGIN" => "https://pmo.example.test",
      "RINTO_PROTOTYPE_PREVIEW_ORIGIN" => "",
      "RINTO_INBOUND_WEBHOOK_ORIGIN" => ""
    }

    previous = Map.new(Map.keys(env), &{&1, System.get_env(&1)})
    System.put_env(env)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  test "validates both endpoints without echoing their values" do
    for variable <- ~w(RINTO_S3_ENDPOINT RINTO_S3_DOWNLOAD_ENDPOINT) do
      for malformed <- [
            "/relative",
            "ftp://s3.example.test",
            "https:///prefix",
            "https://bad%20host/",
            "https://s3.example.test:wrong",
            "https://s3.example.test:65536",
            "https://private:secret-value@s3.example.test/",
            "https://s3.example.test/?key=secret-value",
            "https://s3.example.test/#secret-value"
          ] do
        System.put_env(variable, malformed)
        error = assert_raise RuntimeError, fn -> settings(:prod) end
        assert error.message =~ "#{variable} must be an absolute HTTP(S) URL"
        refute error.message =~ "secret-value"
        refute error.message =~ malformed
      end

      System.put_env(variable, "https://s3.example.test")
    end
  end

  test "requires HTTPS for the effective address in production, not for internal traffic" do
    System.put_env("RINTO_S3_ENDPOINT", "http://s3:9090")

    assert_raise RuntimeError, ~r/Production S3 download URLs require HTTPS/, fn ->
      settings(:prod)
    end

    System.put_env("RINTO_S3_DOWNLOAD_ENDPOINT", "http://outside.example.test")

    assert_raise RuntimeError, ~r/Production S3 download URLs require HTTPS/, fn ->
      settings(:prod)
    end

    System.put_env("RINTO_S3_DOWNLOAD_ENDPOINT", "https://outside.example.test:443/prefix/")
    assert settings(:prod)[:endpoint] == "http://s3:9090"
    assert settings(:prod)[:download_endpoint] == "https://outside.example.test/prefix"
  end

  test "falls back to the normalized internal endpoint and allows isolated HTTP development" do
    System.put_env("RINTO_S3_ENDPOINT", "https://[::1]:443/")
    assert settings(:prod)[:download_endpoint] == "https://[::1]"

    System.put_env("RINTO_S3_ENDPOINT", "http://s3:9090/")
    assert settings(:dev)[:endpoint] == "http://s3:9090"
    assert settings(:dev)[:download_endpoint] == "http://s3:9090"
  end

  defp settings(env) do
    @runtime
    |> Config.Reader.read!(env: env)
    |> Keyword.fetch!(:rinto_pmo)
    |> Keyword.fetch!(Storage)
  end
end
