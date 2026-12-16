import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :rinto_pmo, RintoPMO.Repo,
  username: System.fetch_env!("DB_USER"),
  password: System.fetch_env!("DB_PASSWORD"),
  hostname: System.fetch_env!("DB_HOST"),
  database: "rinto_pmo_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# A fixed token, so that `ConnCase` and `ChannelCase` can present one without
# arranging anything. `config/runtime.exs` deliberately leaves `:test` alone,
# so the environment a developer happens to have cannot reach in here.
config :rinto_pmo, :mcp_grant_policy, mode: "compat", generation: "test", restricted: "[]"
config :rinto_pmo, RintoPMO.Actors, token: "test-actor-token"
config :rinto_pmo, :reference_origin, URI.parse("https://pmo.example.test:8443")
config :rinto_pmo, RintoPMO.MulticaChat.AgentSync, false
config :rinto_pmo, RintoPMO.Notify.ApprovalListeners, false

config :rinto_pmo, :ai, token: "test-ai-token"
config :rinto_pmo, :ai_req_options, plug: {Req.Test, RintoPMO.AI}, retry: false

config :rinto_pmo, :injectors,
  actors: RintoPMO.ActorsMock,
  annotations: RintoPMO.AnnotationsMock,
  attachments: RintoPMO.AttachmentsMock,
  documents: RintoPMO.DocumentsMock,
  tasks: RintoPMO.TasksMock,
  os_process: RintoPMO.OSProcessMock,
  reference_resolver: RintoPMO.References.ResolverMock,
  links: RintoPMO.LinksMock,
  ai: RintoPMO.AIMock,
  search: RintoPMO.SearchMock,
  holidays: RintoPMO.Calendar.HolidaysMock

config :rinto_pmo, RintoPMO.Attachments.Storage,
  endpoint: "https://s3.example.test",
  download_endpoint: "https://download.example.test",
  bucket: "test-bucket",
  region: "us-east-1",
  access_key_id: "test-key",
  secret_access_key: "test-secret",
  req_options: [plug: {Req.Test, RintoPMO.Attachments.Storage}]

# ExOss 1.2.0 sends S3 StorageTask requests through its ExAws transport.
config :ex_aws, :req_opts, plug: {Req.Test, RintoPMO.Attachments.Storage}
config :ex_oss, :req_opts, plug: {Req.Test, RintoPMO.Attachments.Storage}

# Shorter SIGTERM grace so kill/stop tests finish quickly.
config :rinto_pmo, RintoPMO.OSProcess, kill_timeout: 1, drain_timeout: 25

config :rinto_pmo, Oban, testing: :manual, queues: false, plugins: false

config :rinto_pmo,
  publish_webhook_secret: "isolated test destination encryption secret",
  publish_webhook_trusted_hosts: ["localhost", "127.0.0.1"]

# We don't run a server during test. If one is required,
# you can enable the server option below.
# `Phoenix.ConnTest` addresses its requests to `www.example.com`.
config :rinto_pmo_web, :mcp_allowed_hosts, ["localhost", "www.example.com"]

config :rinto_pmo_web, RintoPMOWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "wyKtLkZb6+UMmL2WyZQvFhhQ4naR37ZNq2ON76Zaa6geaGOMc1E0HghHwKp+2ouy",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true
