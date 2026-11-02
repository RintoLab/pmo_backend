defmodule RintoPMOWeb.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      RintoPMOWeb.Telemetry,
      # Runs channel commands off the channel process; see
      # RintoPMOWeb.PiSessionChannel.
      {Task.Supervisor, name: RintoPMOWeb.TaskSupervisor},
      # One server per MCP toolset, before the endpoint, which forwards the
      # `/mcp/<toolset>` paths to them.
      RintoPMOWeb.MCP.Servers.Architect,
      RintoPMOWeb.MCP.Servers.ProductManager,
      RintoPMOWeb.MCP.Servers.Developer,
      RintoPMOWeb.MCP.Servers.All,
      # Start to serve requests, typically the last entry
      RintoPMOWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: RintoPMOWeb.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    RintoPMOWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
