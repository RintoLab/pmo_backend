defmodule RintoPMOWeb.MulticaWebOriginTest do
  use ExUnit.Case, async: false

  @runtime Path.expand("../../../../config/runtime.exs", __DIR__)
  @variable "RINTO_MULTICA_WEB_ORIGIN"

  setup do
    env = %{
      "RINTO_ENV_DIR" => "",
      "DATABASE_URL" => "ecto://localhost/rinto_pmo_config_test",
      @variable => "",
      "RINTO_MULTICA_CHAT_ORIGIN" => "https://chat-api.example.test",
      "RINTO_PROTOTYPE_PREVIEW_ORIGIN" => "",
      "RINTO_INBOUND_WEBHOOK_ORIGIN" => "",
      "RINTO_S3_ENDPOINT" => "https://s3.example.test",
      "RINTO_S3_DOWNLOAD_ENDPOINT" => "",
      "RINTO_S3_BUCKET" => "test-bucket",
      "RINTO_S3_REGION" => "us-east-1",
      "RINTO_S3_ACCESS_KEY_ID" => "test-key",
      "RINTO_S3_SECRET_ACCESS_KEY" => "test-secret"
    }

    previous = Map.new(Map.keys(env), &{&1, System.get_env(&1)})
    System.put_env(env)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)
  end

  test "normalizes a web origin and never falls back to the chat API" do
    assert web_origin() == nil

    System.put_env(@variable, " https://multica.example.test/ ")
    assert web_origin() == "https://multica.example.test"

    System.put_env(@variable, "http://127.0.0.1:4100")
    assert web_origin() == "http://127.0.0.1:4100"
  end

  test "rejects non-origins at startup without disclosing configured credentials" do
    for value <- [
          "multica.example.test",
          "//multica.example.test",
          "https:///missing-host",
          "ftp://multica.example.test",
          "https://user:secret-value@multica.example.test",
          "https://multica.example.test:65536",
          "https://multica.example.test/responsus",
          "https://multica.example.test/?key=secret-value",
          "https://multica.example.test/#secret-value"
        ] do
      System.put_env(@variable, value)
      error = assert_raise RuntimeError, fn -> web_origin() end
      assert error.message =~ "#{@variable} must be an absolute HTTP(S) origin"
      refute error.message =~ "secret-value"
    end
  end

  defp web_origin do
    @runtime
    |> Config.Reader.read!(env: :dev)
    |> get_in([:rinto_pmo_web, :multica_web_origin])
  end
end
