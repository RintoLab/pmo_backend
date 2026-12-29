defmodule RintoPMO.RuntimeEnvTest do
  use ExUnit.Case, async: false

  alias RintoPMO.Setup

  @runtime Path.expand("../../../../config/runtime.exs", __DIR__)
  @test_config Path.expand("../../../../config/test.exs", __DIR__)

  @managed_keys [
    "RINTO_ENV_DIR",
    "DATABASE_URL",
    "MIX_TEST_PARTITION",
    "PGPORT",
    "ECTO_IPV6",
    "POOL_SIZE",
    "PORT",
    "SECRET_KEY_BASE",
    "PHX_HOST",
    "BROWSER_ORIGINS",
    "RINTO_TOKEN",
    "RINTO_OWNER_NAME",
    "RINTO_FRONTEND_ORIGIN",
    "RINTO_PROTOTYPE_PREVIEW_ORIGIN",
    "RINTO_INBOUND_WEBHOOK_ORIGIN",
    "RINTO_MULTICA_WEB_ORIGIN",
    "RINTO_AI_TOKEN",
    "RINTO_AI_BASE_URL",
    "RINTO_AI_EMBEDDING_URI",
    "RINTO_AI_RERANK_URI",
    "RINTO_AI_SCORE_URI",
    "RINTO_AI_EMBEDDING_MODEL",
    "RINTO_AI_RERANK_MODEL",
    "RINTO_AI_SCORE_MODEL",
    "RINTO_S3_ENDPOINT",
    "RINTO_S3_DOWNLOAD_ENDPOINT",
    "RINTO_S3_PROVIDER",
    "RINTO_S3_BUCKET_ADDRESSING",
    "RINTO_S3_ENDPOINT_MODE",
    "RINTO_S3_REGION",
    "RINTO_S3_BUCKET",
    "RINTO_S3_ACCESS_KEY_ID",
    "RINTO_S3_SECRET_ACCESS_KEY",
    "TIDEWAVE_ALLOWED_ORIGINS",
    "DOTENV_ONLY_SENTINEL",
    "USER"
  ]

  @dev_s3_defaults """
  RINTO_S3_ENDPOINT=http://localhost:9000
  RINTO_S3_REGION=us-east-1
  RINTO_S3_BUCKET=rinto-pmo-dev
  RINTO_S3_ACCESS_KEY_ID=minioadmin
  RINTO_S3_SECRET_ACCESS_KEY=minioadmin
  """

  setup do
    previous_env = Map.new(@managed_keys, &{&1, System.get_env(&1)})
    previous_owner_app = Application.fetch_env(:rinto_pmo, :owner_name)

    Enum.each(@managed_keys -- ["USER"], &System.delete_env/1)

    on_exit(fn ->
      Enum.each(previous_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)

      case previous_owner_app do
        {:ok, val} -> Application.put_env(:rinto_pmo, :owner_name, val)
        :error -> Application.delete_env(:rinto_pmo, :owner_name)
      end
    end)

    :ok
  end

  describe "dotenv layering, precedence, and OS isolation" do
    @tag :tmp_dir
    test "merges .env.<env> < .env.<env>.local < OS env without mutating OS env", %{
      tmp_dir: dir
    } do
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        DATABASE_URL=ecto://postgres:base@localhost/base_dev
        RINTO_TOKEN=base-token
        PORT=4001
        DOTENV_ONLY_SENTINEL=from-base
        #{@dev_s3_defaults}
        """
      )

      File.write!(
        Path.join(dir, ".env.dev.local"),
        """
        DATABASE_URL=ecto://postgres:local@db.local/local_dev
        RINTO_TOKEN=local-token
        TIDEWAVE_ALLOWED_ORIGINS= https://a.example.test , , https://b.example.test
        RINTO_OWNER_NAME=Dotenv Owner
        """
      )

      System.put_env(%{"RINTO_ENV_DIR" => dir, "PORT" => "4099"})

      cfg = read_runtime(:dev)

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Repo, :url]) ==
               "ecto://postgres:local@db.local/local_dev"

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Actors, :token]) == "local-token"
      assert get_in(cfg, [:rinto_pmo_web, RintoPMOWeb.Endpoint, :http, :port]) == 4099

      assert get_in(cfg, [:rinto_pmo_web, :tidewave_allowed_origins]) == [
               "https://a.example.test",
               "https://b.example.test"
             ]

      assert get_in(cfg, [:rinto_pmo, :owner_name]) == "Dotenv Owner"
      # Dotenvy must NOT write dotenv keys back into BEAM OS env
      assert System.get_env("DOTENV_ONLY_SENTINEL") == nil
      assert System.get_env("RINTO_TOKEN") == nil
      assert System.get_env("TIDEWAVE_ALLOWED_ORIGINS") == nil
    end

    @tag :tmp_dir
    test "RINTO_ENV_DIR empty string disables dotenv loading completely", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, ".env.test"),
        "DATABASE_URL=ecto://postgres:x@localhost/from_file\n"
      )

      System.put_env(%{
        "RINTO_ENV_DIR" => "",
        "DATABASE_URL" => "ecto://postgres:x@localhost/from_os"
      })

      cfg = read_runtime(:test)

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Repo, :url]) ==
               "ecto://postgres:x@localhost/from_os"
    end

    @tag :tmp_dir
    test "test env ignores dev dotenv files and keeps existing :test guards and AI override contract",
         %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        DATABASE_URL=ecto://postgres:x@localhost/dev_db
        RINTO_AI_TOKEN=dev-ai-secret
        RINTO_TOKEN=dev-token
        #{@dev_s3_defaults}
        """
      )

      File.write!(
        Path.join(dir, ".env.test"),
        "DATABASE_URL=ecto://postgres:x@localhost/test_db\n"
      )

      System.put_env(%{
        "RINTO_ENV_DIR" => dir,
        "RINTO_TOKEN" => "os-token",
        "RINTO_S3_ENDPOINT" => "https://os-s3.example.test",
        "RINTO_FRONTEND_ORIGIN" => "https://os-fe.example.test",
        "RINTO_OWNER_NAME" => "OS Owner"
      })

      cfg = read_runtime(:test)

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Repo, :url]) ==
               "ecto://postgres:x@localhost/test_db"

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Actors]) == nil
      assert get_in(cfg, [:rinto_pmo, RintoPMO.Attachments.Storage]) == nil
      assert get_in(cfg, [:rinto_pmo, :reference_origin]) == nil
      assert get_in(cfg, [:rinto_pmo, :owner_name]) == nil
      assert get_in(cfg, [:rinto_pmo_web, :tidewave_allowed_origins]) == nil
      # Default test does not pick up dev AI token
      assert get_in(cfg, [:rinto_pmo, :ai, :token]) == nil

      # Explicit OS RINTO_AI_* model/URI overrides in :test retain existing contract without leaking dev token
      for {env_key, opt_key, env_val, expected_val} <- [
            {"RINTO_AI_EMBEDDING_URI", :embedding_uri, "custom/emb", "/custom/emb"},
            {"RINTO_AI_RERANK_URI", :rerank_uri, "/custom/rerank", "/custom/rerank"},
            {"RINTO_AI_SCORE_URI", :score_uri, "custom/score", "/custom/score"},
            {"RINTO_AI_EMBEDDING_MODEL", :embedding_model, "qwen3-4b", "qwen3-4b"},
            {"RINTO_AI_RERANK_MODEL", :rerank_model, "qwen3-rerank-4b", "qwen3-rerank-4b"},
            {"RINTO_AI_SCORE_MODEL", :score_model, "qwen3-score-4b", "qwen3-score-4b"}
          ] do
        System.put_env(env_key, env_val)
        cfg_override = read_runtime(:test)
        assert get_in(cfg_override, [:rinto_pmo, :ai, opt_key]) == expected_val
        assert get_in(cfg_override, [:rinto_pmo, :ai, :token]) == nil
        System.delete_env(env_key)
      end

      # Explicit OS RINTO_AI_TOKEN override in :test retains existing contract
      System.put_env("RINTO_AI_TOKEN", "explicit-os-ai-token")
      cfg_with_ai = read_runtime(:test)
      assert get_in(cfg_with_ai, [:rinto_pmo, :ai, :token]) == "explicit-os-ai-token"
    end

    @tag :tmp_dir
    test "prod ignores RINTO_ENV_DIR and decoy .env.prod and preserves missing DATABASE_URL contract",
         %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, ".env.prod"),
        """
        DATABASE_URL=ecto://postgres:decoy@localhost/decoy_prod
        SECRET_KEY_BASE=#{String.duplicate("d", 64)}
        RINTO_FRONTEND_ORIGIN=https://decoy.example.org
        #{@dev_s3_defaults}
        """
      )

      System.put_env(%{
        "RINTO_ENV_DIR" => dir,
        "RINTO_FRONTEND_ORIGIN" => "https://prod.example.org",
        "RINTO_S3_ENDPOINT" => "https://s3.example.org",
        "RINTO_S3_REGION" => "us-east-1",
        "RINTO_S3_BUCKET" => "prod-bucket",
        "RINTO_S3_ACCESS_KEY_ID" => "prod-key",
        "RINTO_S3_SECRET_ACCESS_KEY" => "prod-secret",
        "SECRET_KEY_BASE" => String.duplicate("s", 64)
      })

      assert_raise RuntimeError, ~r/environment variable DATABASE_URL is missing/, fn ->
        read_runtime(:prod)
      end

      System.put_env(%{
        "DATABASE_URL" => "ecto://postgres:real@db.prod/real_prod",
        "MIX_TEST_PARTITION" => "99"
      })

      cfg = read_runtime(:prod)

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Repo, :url]) ==
               "ecto://postgres:real@db.prod/real_prod"

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Repo, :port]) == nil
      assert get_in(cfg, [:rinto_pmo, RintoPMO.Repo, :pool_size]) == 10
    end
  end

  describe "DotenvParser single-quote isolation, command disable, and sanitized errors" do
    @tag :tmp_dir
    test "supports intra-env ${VAR} interpolation and fails closed on undefined ${VAR}", %{
      tmp_dir: dir
    } do
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        BASE_HOST=db.internal
        DATABASE_URL=ecto://postgres:pw@localhost/dev_base
        #{@dev_s3_defaults}
        """
      )

      File.write!(
        Path.join(dir, ".env.dev.local"),
        "DATABASE_URL=ecto://postgres:pw@${BASE_HOST}/dev_override\n"
      )

      System.put_env("RINTO_ENV_DIR", dir)
      cfg = read_runtime(:dev)

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Repo, :url]) ==
               "ecto://postgres:pw@db.internal/dev_override"

      File.write!(
        Path.join(dir, ".env.dev.local"),
        "RINTO_TOKEN=${UNDEFINED_VAR_XYZ}\n"
      )

      error = assert_raise RuntimeError, fn -> read_runtime(:dev) end
      assert error.message =~ ".env.dev.local"
      refute error.message =~ "UNDEFINED_VAR_XYZ"
    end

    @tag :tmp_dir
    test "single-quoted values stay literal without disabling interpolation or $() blocking on following lines",
         %{tmp_dir: dir} do
      marker = Path.join(dir, "cmd_marker")
      System.put_env("RINTO_ENV_DIR", dir)

      # 1. Single-quoted literals stay literal, and following unquoted line expands prior keys
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        X='ok'
        A='${LITERAL}'
        B='$(literal)'
        Y=${X}
        RINTO_TOKEN=${A}
        RINTO_OWNER_NAME=${B}
        DATABASE_URL=ecto://postgres:pw@localhost/dev_${Y}
        #{@dev_s3_defaults}
        """
      )

      cfg = read_runtime(:dev)

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Repo, :url]) ==
               "ecto://postgres:pw@localhost/dev_ok"

      assert get_in(cfg, [:rinto_pmo, RintoPMO.Actors, :token]) == "${LITERAL}"
      assert get_in(cfg, [:rinto_pmo, :owner_name]) == "$(literal)"

      # 2. Single-quoted value followed by unquoted undefined ${MISSING} must fail closed
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        X='ok'
        Y=${MISSING}
        DATABASE_URL=ecto://postgres:pw@localhost/dev_db
        #{@dev_s3_defaults}
        """
      )

      err_missing = assert_raise RuntimeError, fn -> read_runtime(:dev) end
      assert err_missing.message =~ ".env.dev"
      refute err_missing.message =~ "MISSING"

      # 3. Single-quoted value followed by unquoted $(touch marker) must raise disabled error & not execute
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        X='ok'
        Y=$(touch #{marker})
        DATABASE_URL=ecto://postgres:pw@localhost/dev_db
        #{@dev_s3_defaults}
        """
      )

      err_cmd1 = assert_raise RuntimeError, fn -> read_runtime(:dev) end
      assert err_cmd1.message =~ "command substitution $() is disabled"
      assert err_cmd1.message =~ ".env.dev"
      refute err_cmd1.message =~ marker
      refute File.exists?(marker)

      # 4. Single-quoted '$(literal)' followed by unquoted $(touch marker)
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        A='$(literal)'
        B=$(touch #{marker})
        DATABASE_URL=ecto://postgres:pw@localhost/dev_db
        #{@dev_s3_defaults}
        """
      )

      err_cmd2 = assert_raise RuntimeError, fn -> read_runtime(:dev) end
      assert err_cmd2.message =~ "command substitution $() is disabled"
      refute File.exists?(marker)

      # 5. Single-quoted heredoc followed by undefined ${MISSING} and $(touch marker)
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        H='''
        ${NO_EXPAND}
        '''
        Y=${MISSING}
        DATABASE_URL=ecto://postgres:pw@localhost/dev_db
        #{@dev_s3_defaults}
        """
      )

      assert_raise RuntimeError, ~r/failed to parse dotenv file \.env\.dev/, fn ->
        read_runtime(:dev)
      end

      File.write!(
        Path.join(dir, ".env.dev"),
        """
        H='''
        ok
        '''
        Y=$(touch #{marker})
        DATABASE_URL=ecto://postgres:pw@localhost/dev_db
        #{@dev_s3_defaults}
        """
      )

      err_heredoc_cmd = assert_raise RuntimeError, fn -> read_runtime(:dev) end
      assert err_heredoc_cmd.message =~ "command substitution $() is disabled"
      refute File.exists?(marker)

      # 6. Multiline single-quoted value followed by $(touch marker)
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        X='line1
        line2'
        Y=$(touch #{marker})
        DATABASE_URL=ecto://postgres:pw@localhost/dev_db
        #{@dev_s3_defaults}
        """
      )

      err_multi_cmd = assert_raise RuntimeError, fn -> read_runtime(:dev) end
      assert err_multi_cmd.message =~ "command substitution $() is disabled"
      refute File.exists?(marker)

      # 7. Double-quoted escapes work and preserve following interpolation
      File.write!(
        Path.join(dir, ".env.dev"),
        ~s"""
        D="a\\"b\\\\"
        RINTO_OWNER_NAME=${D}
        DATABASE_URL=ecto://postgres:pw@localhost/dev_db
        """ <> @dev_s3_defaults
      )

      cfg_dq = read_runtime(:dev)
      assert get_in(cfg_dq, [:rinto_pmo, :owner_name]) == "a\"b\\"
    end

    @tag :tmp_dir
    test "disables direct $() command substitution and sanitizes syntax/bash errors without secret leakage",
         %{tmp_dir: dir} do
      marker = Path.join(dir, "direct_cmd_marker")
      System.put_env("RINTO_ENV_DIR", dir)

      File.write!(
        Path.join(dir, ".env.test"),
        """
        DATABASE_URL=ecto://postgres:pw@localhost/test_db
        BAD=$(touch #{marker})
        """
      )

      err_cmd = assert_raise RuntimeError, fn -> read_runtime(:test) end
      assert err_cmd.message =~ "command substitution $() is disabled"
      assert err_cmd.message =~ ".env.test"
      refute File.exists?(marker)

      # Malformed line containing secret sentinel
      File.write!(
        Path.join(dir, ".env.test"),
        """
        DATABASE_URL=ecto://postgres:pw@localhost/test_db
        BAD_LINE_WITH_SECRET_SENTINEL_999
        """
      )

      err_syntax = assert_raise RuntimeError, fn -> read_runtime(:test) end
      assert err_syntax.message =~ ".env.test"
      refute err_syntax.message =~ "SECRET_SENTINEL_999"

      # Legacy Bash .env.dev script containing secret sentinel
      File.write!(
        Path.join(dir, ".env.dev"),
        """
        set -a
        source "$(dirname "${BASH_SOURCE[0]}")/.env"
        RINTO_TOKEN="SECRET_SENTINEL_999"
        set +a
        """
      )

      err_bash = assert_raise RuntimeError, fn -> read_runtime(:dev) end
      assert err_bash.message =~ ".env.dev"
      refute err_bash.message =~ "SECRET_SENTINEL_999"
    end
  end

  describe "DATABASE_URL validation, MIX_TEST_PARTITION, and Ecto.Repo.Supervisor merge" do
    test "rejects missing or blank DATABASE_URL in :dev and :test without echoing values" do
      System.put_env(%{
        "RINTO_ENV_DIR" => "",
        "RINTO_S3_ENDPOINT" => "http://localhost:9000",
        "RINTO_S3_REGION" => "us-east-1",
        "RINTO_S3_BUCKET" => "b",
        "RINTO_S3_ACCESS_KEY_ID" => "k",
        "RINTO_S3_SECRET_ACCESS_KEY" => "s"
      })

      for env <- [:dev, :test], bad <- [nil, "", "   "] do
        if is_nil(bad),
          do: System.delete_env("DATABASE_URL"),
          else: System.put_env("DATABASE_URL", bad)

        assert_raise RuntimeError, "environment variable DATABASE_URL is missing or blank", fn ->
          read_runtime(env)
        end
      end
    end

    test "rewrites MIX_TEST_PARTITION in :test and preserves Ecto.Repo.Supervisor Sandbox & pool_size merge" do
      System.put_env("RINTO_ENV_DIR", "")

      test_base =
        @test_config |> Config.Reader.read!(env: :test) |> get_in([:rinto_pmo, RintoPMO.Repo])

      for {partition, expected_db} <- [
            {nil, "rinto_pmo_test"},
            {"", "rinto_pmo_test"},
            {"1", "rinto_pmo_test1"},
            {"_restored", "rinto_pmo_test_restored"},
            {"fact_autopilot", "rinto_pmo_testfact_autopilot"}
          ] do
        if is_nil(partition),
          do: System.delete_env("MIX_TEST_PARTITION"),
          else: System.put_env("MIX_TEST_PARTITION", partition)

        url =
          "ecto://u:p%40%3A%2F%3F%23%25@[::1]:5433/rinto_pmo_test?ssl=true&timeout=5000"

        System.put_env("DATABASE_URL", url)
        runtime_repo = read_runtime(:test) |> get_in([:rinto_pmo, RintoPMO.Repo])

        merged_opts = simulate_ecto_init_config(test_base, runtime_repo)
        assert merged_opts[:database] == expected_db
        assert merged_opts[:username] == "u"
        assert merged_opts[:password] == "p@:/?#%"
        assert merged_opts[:hostname] == "::1"
        assert merged_opts[:port] == 5433
        assert merged_opts[:ssl] == true
        assert merged_opts[:timeout] == 5000
        assert merged_opts[:pool] == Ecto.Adapters.SQL.Sandbox
        assert merged_opts[:pool_size] == System.schedulers_online() * 2
      end

      # Explicit ?pool_size=4 overrides default pool_size per Ecto Keyword.merge semantics while keeping Sandbox
      System.put_env(%{
        "DATABASE_URL" => "ecto://postgres:pw@localhost:5432/custom_test?pool_size=4",
        "MIX_TEST_PARTITION" => "2"
      })

      runtime_repo = read_runtime(:test) |> get_in([:rinto_pmo, RintoPMO.Repo])
      merged_opts = simulate_ecto_init_config(test_base, runtime_repo)
      assert merged_opts[:database] == "custom_test2"
      assert merged_opts[:pool] == Ecto.Adapters.SQL.Sandbox
      assert merged_opts[:pool_size] == 4

      # :dev ignores MIX_TEST_PARTITION
      System.put_env(%{
        "DATABASE_URL" => "ecto://postgres:pw@localhost/rinto_pmo_dev",
        "MIX_TEST_PARTITION" => "1",
        "RINTO_S3_ENDPOINT" => "http://localhost:9000",
        "RINTO_S3_REGION" => "us-east-1",
        "RINTO_S3_BUCKET" => "b",
        "RINTO_S3_ACCESS_KEY_ID" => "k",
        "RINTO_S3_SECRET_ACCESS_KEY" => "s"
      })

      assert read_runtime(:dev) |> get_in([:rinto_pmo, RintoPMO.Repo, :url]) ==
               "ecto://postgres:pw@localhost/rinto_pmo_dev"
    end

    test "unifies dev/test port across Repo.config, ecto.create (Postgrex), and Repo connection even when PGPORT is set" do
      System.put_env(%{
        "RINTO_ENV_DIR" => "",
        "PGPORT" => "55439",
        "RINTO_S3_ENDPOINT" => "http://localhost:9000",
        "RINTO_S3_REGION" => "us-east-1",
        "RINTO_S3_BUCKET" => "b",
        "RINTO_S3_ACCESS_KEY_ID" => "k",
        "RINTO_S3_SECRET_ACCESS_KEY" => "s"
      })

      test_base =
        @test_config |> Config.Reader.read!(env: :test) |> get_in([:rinto_pmo, RintoPMO.Repo])

      for env <- [:dev, :test] do
        base = if env == :test, do: test_base, else: [pool_size: 10]

        # Omitted port defaults to 5432 in Repo.config and Postgrex.Utils.default_opts, ignoring PGPORT
        System.put_env("DATABASE_URL", "ecto://postgres:pw@localhost/rinto_pmo_#{env}")
        runtime_repo = read_runtime(env) |> get_in([:rinto_pmo, RintoPMO.Repo])
        merged = simulate_ecto_init_config(base, runtime_repo)
        assert merged[:port] == 5432
        assert Postgrex.Utils.default_opts(merged)[:port] == 5432

        # Explicit custom port is preserved and ignores PGPORT
        System.put_env("DATABASE_URL", "ecto://postgres:pw@localhost:5433/rinto_pmo_#{env}")
        runtime_repo_custom = read_runtime(env) |> get_in([:rinto_pmo, RintoPMO.Repo])
        merged_custom = simulate_ecto_init_config(base, runtime_repo_custom)
        assert merged_custom[:port] == 5433
        assert Postgrex.Utils.default_opts(merged_custom)[:port] == 5433
      end
    end

    test "sanitizes Ecto URL parse failures and forbidden query/partition inputs in :dev and :test (with and without partition)" do
      System.put_env(%{
        "RINTO_ENV_DIR" => "",
        "RINTO_S3_ENDPOINT" => "http://localhost:9000",
        "RINTO_S3_REGION" => "us-east-1",
        "RINTO_S3_BUCKET" => "b",
        "RINTO_S3_ACCESS_KEY_ID" => "k",
        "RINTO_S3_SECRET_ACCESS_KEY" => "s"
      })

      cases = [
        {:dev, "ecto://u:SECRET_VAL@localhost/", nil,
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/", nil,
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/", "",
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/", "1",
         "DATABASE_URL must include a database name when MIX_TEST_PARTITION is set"},
        {:dev, "ecto://u:SECRET_VAL@localhost/a/b", nil,
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/a/b", nil,
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/a/b", "1",
         "DATABASE_URL must include a database name when MIX_TEST_PARTITION is set"},
        {:dev, "ecto://u:SECRET_VAL@localhost/db?pool_size=oops", nil,
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/db?pool_size=oops", nil,
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/db?pool_size=oops", "1",
         "DATABASE_URL is not a valid Ecto database URL"},
        {:dev, "ecto://u:SECRET_VAL@localhost/db?timeout=oops", nil,
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/db?timeout=oops", "1",
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/db?idle_interval=oops", nil,
         "DATABASE_URL is not a valid Ecto database URL"},
        {:test, "ecto://u:SECRET_VAL@localhost/db?pool=DBConnection.ConnectionPool", nil,
         "DATABASE_URL query parameter pool is not allowed in :test"},
        {:test, "ecto://u:SECRET_VAL@localhost/db?pool=DBConnection.ConnectionPool", "1",
         "DATABASE_URL query parameter pool is not allowed in :test"},
        {:test, "ecto://u:SECRET_VAL@localhost/db?database=other", nil,
         "DATABASE_URL query parameter database is not allowed in :test"},
        {:test, "ecto://u:SECRET_VAL@localhost/db?database=other", "1",
         "DATABASE_URL query parameter database is not allowed in :test"},
        {:test, "ecto://u:SECRET_VAL@localhost/db", "1?ssl=false",
         "MIX_TEST_PARTITION must be a valid database name suffix"},
        {:test, "ecto://u:SECRET_VAL@localhost/db", "../prod",
         "MIX_TEST_PARTITION must be a valid database name suffix"}
      ]

      for {env, url, partition, expected_msg} <- cases do
        System.put_env("DATABASE_URL", url)

        if is_nil(partition),
          do: System.delete_env("MIX_TEST_PARTITION"),
          else: System.put_env("MIX_TEST_PARTITION", partition)

        error = assert_raise RuntimeError, fn -> read_runtime(env) end
        assert error.message == expected_msg
        refute error.message =~ "SECRET_VAL"
        refute error.message =~ "oops"
      end
    end
  end

  describe "RintoPMO.Setup.default_name/0 precedence" do
    test "follows OS RINTO_OWNER_NAME > Application env :owner_name > USER > Me" do
      System.delete_env("RINTO_OWNER_NAME")
      Application.delete_env(:rinto_pmo, :owner_name)
      System.delete_env("USER")
      assert Setup.default_name() == "Me"

      System.put_env("USER", "shell-user")
      assert Setup.default_name() == "shell-user"

      Application.put_env(:rinto_pmo, :owner_name, "dotenv-owner")
      assert Setup.default_name() == "dotenv-owner"

      System.put_env("RINTO_OWNER_NAME", "os-owner")
      assert Setup.default_name() == "os-owner"
    end
  end

  defp read_runtime(env) do
    Config.Reader.read!(@runtime, env: env)
  end

  defp simulate_ecto_init_config(base_config, runtime_repo_config) do
    {:ok, config} =
      Ecto.Repo.Supervisor.init_config(
        :dry_run,
        RintoPMO.Repo,
        :rinto_pmo_config_dry_run,
        Keyword.merge(base_config, runtime_repo_config)
      )

    config
  end
end
