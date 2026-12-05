defmodule RintoPMO.Attachments.RuntimeConfigTest do
  use ExUnit.Case, async: false

  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.Storage

  @runtime Path.expand("../../../../../config/runtime.exs", __DIR__)
  @upload_ttl "RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS"
  @bind_ttl "RINTO_ATTACHMENT_BIND_TTL_SECONDS"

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

    previous = Map.new([@upload_ttl, @bind_ttl | Map.keys(env)], &{&1, System.get_env(&1)})
    System.put_env(env)
    System.delete_env(@upload_ttl)
    System.delete_env(@bind_ttl)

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

  test "loads the attachment deadline defaults and runtime overrides" do
    assert settings(:test, Attachments) == [upload_expires_in: 600, bind_expires_in: 86_400]

    System.put_env(%{@upload_ttl => "90", @bind_ttl => "90"})
    assert settings(:test, Attachments) == [upload_expires_in: 90, bind_expires_in: 90]
  end

  test "fails configuration on invalid deadline values before the application starts" do
    for variable <- [@upload_ttl, @bind_ttl], value <- ["", "0", "-1", "2.5", "600s"] do
      System.put_env(variable, value)

      assert_raise RuntimeError, "#{variable} must be a positive integer in seconds", fn ->
        settings(:test, Attachments)
      end

      System.delete_env(variable)
    end
  end

  test "fails configuration when binding would expire before upload" do
    System.put_env(%{@upload_ttl => "91", @bind_ttl => "90"})

    assert_raise RuntimeError, ~r/RINTO_ATTACHMENT_BIND_TTL_SECONDS must be at least/, fn ->
      settings(:test, Attachments)
    end
  end

  defp settings(env, module \\ Storage) do
    @runtime
    |> Config.Reader.read!(env: env)
    |> Keyword.fetch!(:rinto_pmo)
    |> Keyword.fetch!(module)
  end
end
