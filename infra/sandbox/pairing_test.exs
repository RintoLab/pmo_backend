Code.require_file("pairing.exs", __DIR__)
ExUnit.start()

defmodule SandboxPairingTest do
  use ExUnit.Case, async: true

  setup do
    env = %{
      "ISSUE_UUID" => "example",
      "DB_HOST" => "db",
      "RINTO_FRONTEND_ORIGIN" => "https://example-web.test",
      "RINTO_S3_ENDPOINT" => "http://minio:9000",
      "RINTO_S3_DOWNLOAD_ENDPOINT" => "https://example-s3.test",
      "RINTO_S3_REGION" => "us-east-1",
      "RINTO_S3_BUCKET" => "example",
      "RINTO_S3_PROVIDER" => "custom",
      "RINTO_S3_BUCKET_ADDRESSING" => "path",
      "RINTO_S3_ENDPOINT_MODE" => "service"
    }

    original = %{
      "issue" => "example",
      "pg_volume" => "pg1",
      "database" => "rinto_pmo_dev",
      "minio_volume" => "objects1",
      "store" => "storage1",
      "bucket" => "example",
      "region" => "us-east-1"
    }

    rule = Path.join(__DIR__, "lifecycle.json") |> File.read!() |> JSON.decode!()

    evidence = %{
      "original" => original,
      "observed" => original,
      "open_window_seconds" => 86400,
      "route" => %{
        "store" => "storage1",
        "bucket" => "example",
        "web_origin" => "https://example-web.test",
        "origin" => "https://example-s3.test"
      },
      "lifecycle" => rule
    }

    %{env: env, evidence: evidence}
  end

  test "same pair and sufficient retention", %{env: env, evidence: e} do
    assert SandboxPairing.valid?(e, env)
    assert SandboxPairing.valid?(%{e | "open_window_seconds" => 0}, env)
  end

  test "even a same-name bucket on another volume cannot be reused", %{env: env, evidence: e} do
    for key <- Map.keys(e["original"]) do
      refute SandboxPairing.valid?(put_in(e, ["observed", key], "other"), env)
      refute SandboxPairing.valid?(put_in(e, ["original", key], nil), env)
    end

    for key <- Map.keys(e["route"]) do
      refute SandboxPairing.valid?(put_in(e, ["route", key], "other"), env)
    end

    for key <- Map.keys(env), do: refute(SandboxPairing.valid?(Map.delete(env, key), env))
    refute SandboxPairing.valid?(Map.delete(e, "observed"), env)
    refute SandboxPairing.valid?(e, Map.put(env, "RINTO_S3_BUCKET", "other"))
  end

  test "private phase never substitutes for observed routes", %{env: env, evidence: e} do
    private = Map.delete(e, "route")
    assert SandboxPairing.valid?(private, env, :private)
    refute SandboxPairing.valid?(private, env, :routed)
    refute SandboxPairing.valid?(e, env, :private)
    refute SandboxPairing.valid?(private, env, :unknown)

    refute SandboxPairing.valid?(
             put_in(private, ["observed", "minio_volume"], "other"),
             env,
             :private
           )

    refute SandboxPairing.valid?(%{private | "open_window_seconds" => 259_200}, env, :private)

    refute SandboxPairing.valid?(
             private,
             Map.put(env, "RINTO_FRONTEND_ORIGIN", "http://unsafe.test"),
             :private
           )
  end

  test "missing storage allocation or effective lifecycle cannot pass either phase", %{
    env: env,
    evidence: e
  } do
    for {phase, input} <- [private: Map.delete(e, "route"), routed: e] do
      assert SandboxPairing.valid?(input, env, phase)

      for field <- ~w(pg_volume minio_volume store bucket) do
        refute SandboxPairing.valid?(
                 update_in(input["observed"], &Map.delete(&1, field)),
                 env,
                 phase
               )
      end

      refute SandboxPairing.valid?(Map.delete(input, "lifecycle"), env, phase)
    end
  end

  test "both old and new windows must be strictly shorter", %{env: env, evidence: e} do
    for old <- [nil, -1, 259_200, 259_201] do
      refute SandboxPairing.valid?(%{e | "open_window_seconds" => old}, env)
    end

    for bind <- ["", "599", "259200", "259201"] do
      refute SandboxPairing.valid?(e, Map.put(env, "RINTO_ATTACHMENT_BIND_TTL_SECONDS", bind))
    end

    [rule] = e["lifecycle"]["Rules"]

    for rules <- [
          [],
          [rule, rule],
          [put_in(rule, ["Filter", "Prefix"], "attachments/")],
          [put_in(rule, ["Expiration", "Days"], 1)],
          [Map.put(rule, "Prefix", "")]
        ] do
      refute SandboxPairing.valid?(put_in(e, ["lifecycle", "Rules"], rules), env)
    end
  end
end
