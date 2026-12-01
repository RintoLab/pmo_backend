import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

config :rinto_pmo_web, RintoPMOWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() != :test do
  webhook_secret =
    System.get_env("RINTO_WEBHOOK_SECRET_KEY_BASE") || System.get_env("SECRET_KEY_BASE")

  webhook_trusted_hosts =
    System.get_env("RINTO_WEBHOOK_TRUSTED_HOSTS", "")
    |> String.split(",", trim: true)
    |> Enum.map(fn host -> host |> String.trim() |> String.downcase() end)

  config :rinto_pmo,
    publish_webhook_secret: webhook_secret,
    publish_webhook_trusted_hosts: webhook_trusted_hosts
end

# erlexec's exec-port refuses to start without SHELL, which releases running
# under systemd or Docker frequently leave unset.
if System.get_env("SHELL") in [nil, ""] do
  System.put_env("SHELL", "/bin/sh")
end

# Pi and the OAuth helper must resolve the same executable and agent directory.
# Defaults deliberately remain Pi's own defaults; these are deployment escape
# hatches for installations whose systemd PATH or home layout differs.
pi_executable = System.get_env("RINTO_PI_EXECUTABLE", "") |> String.trim()
pi_agent_dir = System.get_env("RINTO_PI_AGENT_DIR", "") |> String.trim()
pi_auth_helper_runtime = System.get_env("RINTO_PI_AUTH_HELPER_RUNTIME", "") |> String.trim()

if pi_executable != "", do: config(:rinto_pmo, pi_executable: pi_executable)

if pi_agent_dir != "" do
  # Pi itself only knows PI_CODING_AGENT_DIR. Set it in the BEAM environment as
  # well as application config so every existing direct Pi spawn inherits it.
  System.put_env("PI_CODING_AGENT_DIR", pi_agent_dir)
  config :rinto_pmo, pi_agent_dir: pi_agent_dir
end

if pi_auth_helper_runtime != "" do
  config :rinto_pmo, pi_auth_helper_runtime: pi_auth_helper_runtime
end

# A development server reads skills directly from the checkout. Its topic
# processes must not also discover the user's installed production copies.
# Tests supply their own paths rather than inheriting a developer's selection.
pi_skills_dir = System.get_env("RINTO_PI_SKILLS_DIR", "") |> String.trim()

if config_env() != :test and pi_skills_dir != "" do
  config :rinto_pmo, pi_skills_dir: Path.expand(pi_skills_dir)
end

# The token every request carries. It is agreed in advance rather than issued:
# the same value goes here and into the configuration of each thing that calls
# this API, because there is no way to distribute it from here -- every client
# reads its own copy from its own file. See `RintoPMO.Actors`.
#
# Absent is a valid state and not a default-open one: a server with no token
# refuses every request, which is what an installation nobody has configured
# should do. `:test` is skipped so that a developer's own `RINTO_TOKEN` cannot
# quietly become what the suite authenticates with.
if config_env() != :test do
  config :rinto_pmo, RintoPMO.Actors, token: System.get_env("RINTO_TOKEN")
end

# Knowledge-library limits. Empty values retain defaults. Use positive byte/time
# limits, or zero for sync rows to leave all fact embedding to the worker.
knowledge_limit = fn name, default, minimum ->
  case Integer.parse(System.get_env(name, "")) do
    {value, ""} when value >= minimum -> value
    _ -> default
  end
end

config :rinto_pmo_web, RintoPMOWeb.KnowledgeAPI,
  habit_body_bytes: knowledge_limit.("RINTO_HABIT_BODY_BYTES", 8_192, 1),
  habit_reference_bytes: knowledge_limit.("RINTO_HABIT_REFERENCE_BYTES", 32_768, 1),
  skill_server_bytes: knowledge_limit.("RINTO_SKILL_SERVER_BYTES", 65_536, 1),
  skill_client_bytes: knowledge_limit.("RINTO_SKILL_CLIENT_BYTES", 65_536, 1)

config :rinto_pmo, RintoPMO.Knowledge.FactIndex,
  sync_rows: knowledge_limit.("RINTO_FACT_SYNC_ROWS", 2, 0),
  sync_ms: knowledge_limit.("RINTO_FACT_SYNC_MS", 1_500, 1),
  retry_initial_seconds: knowledge_limit.("RINTO_FACT_RETRY_INITIAL_SECONDS", 30, 1),
  retry_max_seconds: knowledge_limit.("RINTO_FACT_RETRY_MAX_SECONDS", 3_600, 1)

if config_env() != :test do
  trusted_proxy =
    case :inet.parse_address(
           String.to_charlist(System.get_env("RINTO_CONFIRMATION_PROXY_IP", ""))
         ) do
      {:ok, address} -> address
      {:error, _} -> nil
    end

  config :rinto_pmo_web, RintoPMOWeb.ConfirmationSession,
    origin: System.get_env("RINTO_CONFIRMATION_ORIGIN"),
    actor_id: System.get_env("RINTO_CONFIRMATION_ACTOR_ID"),
    credential_sha256: System.get_env("RINTO_CONFIRMATION_TOKEN_SHA256"),
    trusted_proxy_ip: trusted_proxy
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
ai_token = "RINTO_AI_TOKEN" |> System.get_env("") |> String.trim()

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
ai_env = fn name -> name |> System.get_env("") |> String.trim() end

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

# Attachment bytes are machine-local data and must outlive a release deploy,
# so their location is supplied when the application starts rather than baked
# into the release. Tests keep using the isolated scratch root from test.exs;
# a developer's or CI worker's environment must not override it.
if config_env() != :test do
  storage_root =
    "RINTO_STORAGE_ROOT"
    |> System.get_env("")
    |> String.trim()

  if storage_root == "" do
    raise "environment variable RINTO_STORAGE_ROOT is missing or blank"
  end

  config :rinto_pmo, RintoPMO.Attachments, root: storage_root
end

# Where the repositories registered against a project are kept on disk, so the
# agent can read a project's code while discussing its documents.
#
# Absent means the feature is off: nothing is cloned, and a request for a
# checkout is refused. That is the right default -- a machine that has not been
# told where to put working copies should not invent a location -- and it makes
# turning this on a configuration change rather than a deploy.
#
# Blank counts as absent, for the same reason RINTO_AI_TOKEN does: an
# environment file written from a template has `RINTO_WORKSPACE_ROOT=` in it,
# and an empty string would otherwise become a path relative to the release
# directory, which a deploy replaces.
workspace_root = "RINTO_WORKSPACE_ROOT" |> System.get_env("") |> String.trim()

if workspace_root != "" do
  config :rinto_pmo, RintoPMO.Workspace, root: workspace_root
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :rinto_pmo, RintoPMO.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  # The origins a browser may open the socket from, which is not the same thing
  # as `url[host]` below. The frontend is served same-origin under its own name
  # and only ever talks to that one; this API answers to a different name, which
  # is what the CLI dials. `check_origin: true` -- the default -- compares the
  # `Origin` header against `url[host]` with a plain string equality, so leaving
  # it to that refuses every browser with a 403, raised inside the transport
  # before `RintoPMOWeb.PiSocket.connect/3` is ever reached.
  #
  # Only browsers send `Origin`, and a request carrying none is let through
  # whatever this says -- so the CLI is unaffected either way, and a wrong value
  # here stays invisible until the first browser opens a socket.
  #
  # Comma-separated absolute origins, each with its scheme. A leading `*.` label
  # is a suffix match, so `https://*.example.com` covers the bare name and
  # everything under it. Unset falls back to `true`, which is the case where the
  # frontend and this API answer to the same name.
  browser_origins =
    case System.get_env("BROWSER_ORIGINS") do
      empty when empty in [nil, ""] -> true
      list -> list |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    end

  # `/mcp` answers to the public name, and to loopback for the topic agents
  # running on this host, which dial it directly rather than through the proxy.
  config :rinto_pmo_web,
         :mcp_allowed_hosts,
         ["localhost", "127.0.0.1", System.get_env("PHX_HOST") || "localhost"]

  config :rinto_pmo_web, RintoPMOWeb.Endpoint,
    # The external address this is reached at, through the reverse proxy in
    # front of it. Only `url/1` and verified routes read it, and this API
    # returns ids rather than links, so a wrong value is cosmetic -- but
    # `example.com` was worse than cosmetic to leave lying in the config.
    url: [host: System.get_env("PHX_HOST") || "localhost", port: 443, scheme: "https"],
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

  config :rinto_pmo, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")
end

if config_env() != :test do
  relay_origins =
    System.get_env("RINTO_NOTIFY_LINK_ORIGINS", "")
    |> String.split(",", trim: true)
    |> Enum.map(fn origin ->
      text = String.trim(origin)

      case URI.new(text) do
        {:ok,
         %URI{
           scheme: "https",
           host: host,
           userinfo: nil,
           port: port,
           path: path,
           query: nil,
           fragment: nil
         }}
        when is_binary(host) and host != "" and port in 1..65535 and path in [nil, "", "/"] ->
          {String.downcase(host), port}

        _invalid ->
          raise "RINTO_NOTIFY_LINK_ORIGINS must contain HTTPS origins"
      end
    end)

  rate_limit =
    case Integer.parse(System.get_env("RINTO_NOTIFY_RATE_LIMIT", "5")) do
      {value, ""} when value > 0 -> value
      _invalid -> raise "RINTO_NOTIFY_RATE_LIMIT must be a positive integer"
    end

  config :rinto_pmo, RintoPMO.Notify,
    enabled: System.get_env("RINTO_NOTIFY_ENABLED") in ["1", "true"],
    key_file: System.get_env("RINTO_NOTIFY_KEY_FILE"),
    link_origins: relay_origins,
    rate_limit: rate_limit,
    tenant_key: System.get_env("RINTO_NOTIFY_TENANT_KEY"),
    operator_email: System.get_env("RINTO_NOTIFY_OPERATOR_EMAIL")
end
