defmodule RintoPMO.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      RintoPMO.Repo,
      {Finch, name: RintoPMO.PublishWebhooks.Finch},
      RintoPMO.Notify.Tokens,
      {DynamicSupervisor, name: RintoPMO.Notify.BindingSupervisor, strategy: :one_for_one},
      {Oban, Application.fetch_env!(:rinto_pmo, Oban)},
      {DNSCluster, query: Application.get_env(:rinto_pmo, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: RintoPMO.PubSub},
      # Isolates model discovery from the catalog that starts it; see
      # RintoPMO.Agent.ModelCatalog.
      {Task.Supervisor, name: RintoPMO.TaskSupervisor},
      RintoPMO.OSProcess.Supervisor,
      RintoPMO.Agent.PiSession.Supervisor,
      RintoPMO.Agent.CodexAuth,
      RintoPMO.Conversations.Recorder.Supervisor,
      RintoPMO.Documents.Session.Supervisor,
      RintoPMO.Agent.ModelCatalog,
      # The queue that keeps two git checkouts out of one directory. Started
      # whether or not a workspace is configured; see its moduledoc.
      RintoPMO.Workspace.Server,
      # The dependency edges, held in memory so the cycle check never queries.
      # After the Repo, because it loads from it on start.
      RintoPMO.Tasks.DependencyGraph
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: RintoPMO.Supervisor)
  end
end
