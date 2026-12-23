defmodule RintoPMOWeb.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias RintoPMOWeb.PrototypePreview.Listener

  @impl true
  def start(_type, _args) do
    children = [
      RintoPMOWeb.Telemetry,
      # Start the combined server before the endpoint that serves it at /mcp.
      {RintoPMOWeb.MCP.Servers.All,
       runtime: [
         sse_replay_max_stream_bytes: 16 * 1024 * 1024,
         sse_replay_max_total_bytes: 256 * 1024 * 1024
       ]},
      # Start to serve requests, typically the last entry
      RintoPMOWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: RintoPMOWeb.Supervisor]
    Supervisor.start_link(children ++ Listener.children(), opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    RintoPMOWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
