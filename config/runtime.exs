import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

no_shell_cmd = fn _cmd, _args, _opts ->
  throw(:dotenv_command_substitution_disabled)
end

vars =
  case config_env() do
    env when env in [:dev, :test] ->
      file_sources =
        case System.get_env("RINTO_ENV_DIR") do
          "" ->
            []

          custom_dir when is_binary(custom_dir) ->
            [
              Path.absname(".env.#{env}", custom_dir),
              Path.absname(".env.#{env}.local", custom_dir)
            ]

          nil ->
            env_dir = Path.expand("../envs", __DIR__)

            [
              Path.absname(".env.#{env}", env_dir),
              Path.absname(".env.#{env}.local", env_dir)
            ]
        end

      file_sources
      |> Enum.reduce(%{}, fn file, acc ->
        try do
          case Dotenvy.source([acc, file],
                 side_effect: nil,
                 sys_cmd_fn: no_shell_cmd,
                 parser: RintoPMO.DotenvParser
               ) do
            {:ok, merged} ->
              merged

            {:error, _reason} ->
              raise "failed to parse dotenv file #{Path.basename(file)} (use pure KEY=value syntax without shell commands)"
          end
        rescue
          e in RuntimeError ->
            if String.starts_with?(e.message, "failed to parse dotenv file ") do
              reraise e, __STACKTRACE__
            else
              raise "failed to parse dotenv file #{Path.basename(file)} (use pure KEY=value syntax without shell commands)"
            end

          _ ->
            raise "failed to parse dotenv file #{Path.basename(file)} (use pure KEY=value syntax without shell commands)"
        catch
          :throw, :dotenv_command_substitution_disabled ->
            raise "command substitution $() is disabled in dotenv file #{Path.basename(file)}"
        end
      end)
      |> Map.merge(System.get_env())

    _prod ->
      Dotenvy.source!([System.get_env()], side_effect: nil)
  end

get_env = fn name -> Map.get(vars, name) end

get_env_default = fn name, default ->
  case Map.get(vars, name) do
    nil -> default
    value -> value
  end
end

config :rinto_pmo_web, RintoPMOWeb.Endpoint,
  http: [port: String.to_integer(get_env_default.("PORT", "4000"))]

positive_seconds = fn name, default ->
  case Integer.parse(get_env_default.(name, default)) do
    {seconds, ""} when seconds > 0 -> seconds
    _invalid -> raise "#{name} must be a positive integer in seconds"
  end
end

upload_ttl = positive_seconds.("RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS", "600")
bind_ttl = positive_seconds.("RINTO_ATTACHMENT_BIND_TTL_SECONDS", "86400")

if bind_ttl < upload_ttl do
  raise "RINTO_ATTACHMENT_BIND_TTL_SECONDS must be at least RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS"
end

config :rinto_pmo, RintoPMO.Attachments,
  upload_expires_in: upload_ttl,
  bind_expires_in: bind_ttl

if config_env() == :dev do
  tidewave_allowed_origins =
    get_env_default.("TIDEWAVE_ALLOWED_ORIGINS", "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  config :rinto_pmo_web, :tidewave_allowed_origins, tidewave_allowed_origins
end

if config_env() != :test do
  case get_env.("RINTO_OWNER_NAME") do
    owner_name when is_binary(owner_name) and owner_name != "" ->
      config :rinto_pmo, :owner_name, owner_name

    _ ->
      :ok
  end

  case get_env.("RINTO_FRONTEND_ORIGIN") do
    value when value in [nil, ""] ->
      if config_env() == :prod,
        do: raise("RINTO_FRONTEND_ORIGIN is required for stable PMO links")

    value ->
      case RintoPMO.References.Web.parse_origin(value) do
        {:ok, origin} ->
          config :rinto_pmo, :reference_origin, origin

        {:error, _} ->
          raise "RINTO_FRONTEND_ORIGIN must be an absolute HTTPS origin without a path"
      end
  end

  case get_env.("RINTO_PROTOTYPE_PREVIEW_ORIGIN") do
    origin when origin in [nil, ""] ->
      :ok

    origin ->
      dev_instance = if config_env() == :dev, do: get_env.("RINTO_PROTOTYPE_DEV_INSTANCE")

      config :rinto_pmo_web, RintoPMOWeb.PrototypePreview.Settings,
        origin: origin,
        frame_origin: get_env.("RINTO_PROTOTYPE_FRAME_ORIGIN"),
        api_host: get_env_default.("PHX_HOST", "localhost"),
        bind_ip: get_env.("RINTO_PROTOTYPE_PREVIEW_BIND_IP"),
        port: String.to_integer(get_env_default.("RINTO_PROTOTYPE_PREVIEW_PORT", "4101")),
        dev_instance: dev_instance

      if dev_instance do
        # In the opt-in Compose overlay, keep the regular Endpoint (including
        # Tidewave) off preview-ingress; only the static listener uses it.
        {:ok, pairing_ip} = :inet.getaddr(String.to_charlist("api-#{dev_instance}"), :inet)

        config :rinto_pmo_web, RintoPMOWeb.Endpoint,
          http: [ip: pairing_ip],
          secret_key_base: Base.encode64(:crypto.strong_rand_bytes(48))
      end
  end

  # Sender-facing HTTP(S) origin, independent of the management request host.
  case get_env.("RINTO_INBOUND_WEBHOOK_ORIGIN") do
    value when value in [nil, ""] ->
      :ok

    value ->
      case URI.new(value) do
        {:ok,
         %URI{scheme: scheme, host: host, path: path, query: nil, fragment: nil, userinfo: nil}}
        when scheme in ["http", "https"] and is_binary(host) and host != "" and
               path in [nil, "", "/"] ->
          config :rinto_pmo_web, :inbound_webhook_origin, String.trim_trailing(value, "/")

        _ ->
          raise "RINTO_INBOUND_WEBHOOK_ORIGIN must be an absolute HTTP(S) origin, without a path"
      end
  end

  # Browser-facing origin for issue links, independent of the Multica chat API.
  case "RINTO_MULTICA_WEB_ORIGIN" |> get_env_default.("") |> String.trim() do
    "" ->
      :ok

    value ->
      case URI.new(value) do
        {:ok,
         %URI{
           scheme: scheme,
           host: host,
           port: port,
           path: path,
           query: nil,
           fragment: nil,
           userinfo: nil
         } = uri}
        when scheme in ["http", "https"] and is_binary(host) and host != "" and
               port in 1..65535 and path in [nil, "", "/"] ->
          config :rinto_pmo_web, :multica_web_origin, URI.to_string(%{uri | path: nil})

        _ ->
          raise "RINTO_MULTICA_WEB_ORIGIN must be an absolute HTTP(S) origin, without a path or credentials"
      end
  end

  # Admin-supplied, source-specific browse origins; never take one from the event.
  case Jason.decode(get_env_default.("RINTO_GITEA_BROWSER_BASES", "{}")) do
    {:ok, bases} when is_map(bases) ->
      config :rinto_pmo, :gitea_browser_bases, bases

    _invalid ->
      config :rinto_pmo, :gitea_browser_bases, %{}
  end

  webhook_secret =
    get_env.("RINTO_WEBHOOK_SECRET_KEY_BASE") || get_env.("SECRET_KEY_BASE")

  webhook_trusted_hosts =
    get_env_default.("RINTO_WEBHOOK_TRUSTED_HOSTS", "")
    |> String.split(",", trim: true)
    |> Enum.map(fn host -> host |> String.trim() |> String.downcase() end)

  config :rinto_pmo,
    publish_webhook_secret: webhook_secret,
    publish_webhook_trusted_hosts: webhook_trusted_hosts

  config :rinto_pmo, RintoPMO.MulticaChat.Client,
    origin: get_env.("RINTO_MULTICA_CHAT_ORIGIN"),
    workspace_id: get_env.("RINTO_MULTICA_CHAT_WORKSPACE_ID"),
    token: get_env.("RINTO_MULTICA_CHAT_TOKEN")
end

# erlexec's exec-port refuses to start without SHELL, which releases running
# under systemd or Docker frequently leave unset.
if System.get_env("SHELL") in [nil, ""] do
  System.put_env("SHELL", "/bin/sh")
end

# The human REST/WS token. It is agreed in advance rather than issued:
# the same value goes here and into the configuration of each thing that calls
# this API, because there is no way to distribute it from here -- every client
# reads its own copy from its own file. See `RintoPMO.Actors`.
#
# Absent is a valid state and not a default-open one: a server with no token
# refuses every request, which is what an installation nobody has configured
# should do. `:test` is skipped so that a developer's own `RINTO_TOKEN` cannot
# quietly become what the suite authenticates with.
if config_env() != :test do
  config :rinto_pmo, RintoPMO.Actors, token: get_env.("RINTO_TOKEN")
end

# Change mode only behind a drained management ingress. Absence of a verified
# restriction set is not an empty set. Tests supply an isolated policy.
if config_env() != :test do
  config :rinto_pmo, :mcp_grant_policy,
    mode: get_env.("RINTO_MCP_WRITE_MODE"),
    generation: get_env.("RINTO_MCP_WRITE_GENERATION"),
    restricted: get_env.("RINTO_MCP_RESTRICTED_IDS")
end

# This deadline controls management input only; it never affects existing grants.
case get_env.("RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL") do
  nil ->
    :ok

  value ->
    case DateTime.from_iso8601(value) do
      {:ok, until, 0} ->
        config :rinto_pmo, :mcp_legacy_key_issuance_until, until

      _invalid ->
        raise "RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL must be an ISO 8601 UTC timestamp"
    end
end

# The credential for the inference service in `config/config.exs`. Read here
# rather than there for the same reason `RINTO_TOKEN` is: a token committed to
# a tracked file is a token that has leaked.
#
# Absent is a valid state -- nothing is embedded, and whatever depends on that
# says so -- rather than a reason to refuse to boot. A developer without the
# service configured should still be able to run the rest of the system.
#
# Blank counts as absent. `RINTO_AI_TOKEN=` with nothing after it is what an
# environment file written from a template looks like, and an empty string is
# truthy here -- so without this the release would send `Bearer ` and read the
# service's 401 back as an outage, which is the one diagnosis that sends
# somebody to look at the wrong machine.
ai_token = "RINTO_AI_TOKEN" |> get_env_default.("") |> String.trim()

if ai_token != "" do
  config :rinto_pmo, :ai, token: ai_token
end

# The rest of the same service: where it answers and what it serves. Compiled
# defaults are in `config/config.exs`; each of these overrides one of them, so
# pointing an installation at a different gateway -- or asking it for a bigger
# model -- is a configuration change rather than a rebuild.
#
# Absent leaves the compiled default in place, and blank counts as absent, for
# the reason RINTO_AI_TOKEN does: an environment file written from a template
# carries every key with nothing after the `=`, and an empty base URL would
# turn every call into a request against a relative path.
#
# Nothing here can fail a boot. These name an address; whether anything answers
# there is not a question this file can ask, and a release that refused to
# start over a typo'd URI would take the whole API down for the one feature
# that degrades gracefully anyway.
ai_env = fn name -> name |> get_env_default.("") |> String.trim() end

ai_base_url =
  case ai_env.("RINTO_AI_BASE_URL") do
    "" ->
      []

    # `post/2` builds a call by concatenating a URI onto this, and a base URL
    # copied out of a browser ends in a slash as often as not. `/v1//embeddings`
    # is a 404 whose cause is one character wide.
    url ->
      [base_url: String.trim_trailing(url, "/")]
  end

ai_uris =
  Enum.flat_map(
    [
      embedding_uri: "RINTO_AI_EMBEDDING_URI",
      rerank_uri: "RINTO_AI_RERANK_URI",
      score_uri: "RINTO_AI_SCORE_URI"
    ],
    fn {key, name} ->
      case ai_env.(name) do
        "" -> []
        "/" <> _ = uri -> [{key, uri}]
        # The other half of that concatenation: a URI written without its
        # leading slash grafts itself onto the last segment of the base URL.
        uri -> [{key, "/" <> uri}]
      end
    end
  )

# Three names rather than one because the endpoints are free to serve different
# models, and `config/config.exs` explains why they eventually will.
#
# `RINTO_AI_EMBEDDING_MODEL` is the one to be careful with, and it is careful in
# a way the other two are not: every `embedding` column is declared with the
# dimensions of the model that filled it. Point this at a model of a different
# size and the next write fails on a dimension mismatch -- loud, and recoverable
# by putting the name back. Point it at a *different model of the same size* and
# nothing fails at all: the new vectors are simply not comparable with the old
# ones, and search quietly returns worse answers over a corpus embedded by two
# models. Changing this means clearing every `embedding` column and letting the
# worker refill them. See docs/deployment.md §1.
ai_models =
  Enum.flat_map(
    [
      embedding_model: "RINTO_AI_EMBEDDING_MODEL",
      rerank_model: "RINTO_AI_RERANK_MODEL",
      score_model: "RINTO_AI_SCORE_MODEL"
    ],
    fn {key, name} ->
      case ai_env.(name) do
        "" -> []
        model -> [{key, model}]
      end
    end
  )

ai_overrides = ai_base_url ++ ai_uris ++ ai_models

if ai_overrides != [] do
  config :rinto_pmo, :ai, ai_overrides
end

if config_env() != :test do
  env = fn name -> String.trim(get_env_default.(name, "")) end

  required = fn name ->
    case env.(name) do
      "" -> raise "environment variable #{name} is missing or blank"
      value -> value
    end
  end

  parse_endpoint = fn name, value ->
    with {:ok,
          %URI{scheme: scheme, host: host, port: port, query: nil, fragment: nil, userinfo: nil} =
            uri}
         when scheme in ["http", "https"] and is_binary(host) and host != "" and port in 1..65535 <-
           URI.new(value),
         true <-
           Regex.match?(
             ~r/\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.?\z/i,
             host
           ) or
             match?({:ok, _}, :inet.parse_ipv6_address(String.to_charlist(host))) do
      # Preserve the configured prefix; leave bucket addressing to ExOss.
      %{uri | path: String.trim_trailing(uri.path || "", "/")}
    else
      _ -> raise "#{name} must be an absolute HTTP(S) URL without credentials, query, or fragment"
    end
  end

  endpoint_name = "RINTO_S3_ENDPOINT"
  download_name = "RINTO_S3_DOWNLOAD_ENDPOINT"
  endpoint = parse_endpoint.(endpoint_name, required.(endpoint_name))

  download_endpoint =
    case env.(download_name) do
      "" -> endpoint
      explicit -> parse_endpoint.(download_name, explicit)
    end

  if config_env() == :prod and download_endpoint.scheme != "https" do
    raise "Production S3 download URLs require HTTPS via #{download_name} or its #{endpoint_name} fallback"
  end

  enum = fn name, choices, default ->
    case env.(name) do
      "" -> default
      value -> Map.get(choices, value) || raise "unknown value for #{name}"
    end
  end

  provider =
    enum.(
      "RINTO_S3_PROVIDER",
      %{"custom" => :custom, "aws" => :aws, "qiniu" => :qiniu, "aliyun" => :aliyun},
      :custom
    )

  addressing =
    enum.(
      "RINTO_S3_BUCKET_ADDRESSING",
      %{"path" => :path, "virtual" => :virtual},
      if(provider == :aliyun, do: :virtual, else: :path)
    )

  endpoint_mode =
    enum.("RINTO_S3_ENDPOINT_MODE", %{"service" => :service, "bucket" => :bucket}, :service)

  case {provider, addressing, endpoint_mode} do
    {:aliyun, :virtual, _} ->
      unless Enum.all?([endpoint, download_endpoint], &(&1.path in [nil, ""])),
        do: raise("Native OSS requires origin-only endpoints without a path prefix")

    {other, :path, :service} when other != :aliyun ->
      :ok

    {other, :virtual, :bucket} when other != :aliyun ->
      :ok

    _ ->
      raise "Incompatible RINTO_S3_PROVIDER, RINTO_S3_BUCKET_ADDRESSING or RINTO_S3_ENDPOINT_MODE"
  end

  config :rinto_pmo, RintoPMO.Attachments.Storage,
    provider: provider,
    bucket_addressing: addressing,
    endpoint_mode: endpoint_mode,
    endpoint: URI.to_string(endpoint),
    download_endpoint: URI.to_string(download_endpoint),
    bucket: required.("RINTO_S3_BUCKET"),
    region: required.("RINTO_S3_REGION"),
    access_key_id: required.("RINTO_S3_ACCESS_KEY_ID"),
    secret_access_key: required.("RINTO_S3_SECRET_ACCESS_KEY")
end

if config_env() in [:dev, :test] do
  raw_database_url = get_env.("DATABASE_URL")

  if is_nil(raw_database_url) or String.trim(raw_database_url) == "" do
    raise "environment variable DATABASE_URL is missing or blank"
  end

  parsed_database_uri =
    case URI.new(raw_database_url) do
      {:ok, uri} -> uri
      {:error, _} -> raise "DATABASE_URL is not a valid URI"
    end

  database_url =
    if config_env() == :test do
      if is_binary(parsed_database_uri.query) and parsed_database_uri.query != "" do
        Enum.each(URI.query_decoder(parsed_database_uri.query), fn {key, _val} ->
          if key in ["pool", "database"] do
            raise "DATABASE_URL query parameter #{key} is not allowed in :test"
          end
        end)
      end

      case get_env.("MIX_TEST_PARTITION") do
        partition when partition in [nil, ""] ->
          raw_database_url

        partition ->
          unless String.trim(partition) == partition and
                   not Regex.match?(~r/[\s\/?#%\x00-\x1f\x7f]/, partition) do
            raise "MIX_TEST_PARTITION must be a valid database name suffix"
          end

          with true <-
                 is_binary(parsed_database_uri.scheme) and parsed_database_uri.scheme != "",
               true <- is_binary(parsed_database_uri.host) and parsed_database_uri.host != "",
               "/" <> db when db != "" <- parsed_database_uri.path,
               false <- String.contains?(db, "/") do
            URI.to_string(%{parsed_database_uri | path: parsed_database_uri.path <> partition})
          else
            _ ->
              raise "DATABASE_URL must include a database name when MIX_TEST_PARTITION is set"
          end
      end
    else
      raw_database_url
    end

  try do
    _ = Ecto.Repo.Supervisor.parse_url(database_url)
  rescue
    _ ->
      raise "DATABASE_URL is not a valid Ecto database URL"
  end

  maybe_ipv6 = if get_env.("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :rinto_pmo, RintoPMO.Repo,
    url: database_url,
    port: parsed_database_uri.port || 5432,
    socket_options: maybe_ipv6
end

if config_env() == :prod do
  database_url =
    get_env.("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if get_env.("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :rinto_pmo, RintoPMO.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(get_env.("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    get_env.("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  # The origins a browser may open the socket from, which is not the same thing
  # as `url[host]` below. The frontend is served same-origin under its own name
  # and only ever talks to that one; this API answers to a different name, which
  # is what API clients use. `check_origin: true` -- the default -- compares the
  # `Origin` header against `url[host]` with a plain string equality, so leaving
  # it to that refuses every browser with a 403, raised inside the transport
  # before `RintoPMOWeb.ChatSocket.connect/3` is ever reached.
  #
  # Only browsers send `Origin`, and a request carrying none is let through
  # whatever this says -- so non-browser clients are unaffected either way, and a wrong value
  # here stays invisible until the first browser opens a socket.
  #
  # Comma-separated absolute origins, each with its scheme. A leading `*.` label
  # is a suffix match, so `https://*.example.com` covers the bare name and
  # everything under it. Unset falls back to `true`, which is the case where the
  # frontend and this API answer to the same name.
  browser_origins =
    case get_env.("BROWSER_ORIGINS") do
      empty when empty in [nil, ""] -> true
      list -> list |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    end

  # `/mcp` answers to the public name, and to loopback for the topic agents
  # running on this host, which dial it directly rather than through the proxy.
  config :rinto_pmo_web,
         :mcp_allowed_hosts,
         ["localhost", "127.0.0.1", get_env.("PHX_HOST") || "localhost"]

  config :rinto_pmo_web, RintoPMOWeb.Endpoint,
    # The external address this is reached at, through the reverse proxy in
    # front of it. Only `url/1` and verified routes read it, and this API
    # returns ids rather than links, so a wrong value is cosmetic -- but
    # `example.com` was worse than cosmetic to leave lying in the config.
    url: [host: get_env.("PHX_HOST") || "localhost", port: 443, scheme: "https"],
    check_origin: browser_origins,
    http: [
      # All interfaces, and it has to stay that way: the reverse proxy in front
      # of this connects from off the box. Loopback here would answer the
      # deploy's own health check and nothing else, which is the worst shape a
      # misconfiguration can take -- green pipeline, dead service.
      #
      # This is the IPv6 wildcard, which accepts IPv4 too on any system with
      # `net.ipv6.bindv6only=0` (the default on Debian and Ubuntu). If the proxy
      # can reach the port but gets connection refused, that setting is the
      # first thing to check; `{0, 0, 0, 0}` forces IPv4-only.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base,
    # A release does not run `mix phx.server`, so nothing else would ever tell
    # the endpoint to listen. Without this the release boots, stays up, and
    # answers nothing -- which looks exactly like a network problem.
    server: true

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :rinto_pmo_web, RintoPMOWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :rinto_pmo_web, RintoPMOWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  config :rinto_pmo, :dns_cluster_query, get_env.("DNS_CLUSTER_QUERY")
end
