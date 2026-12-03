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
      # Start before Oban: the embedding worker uses this supervisor for fact indexing.
      {Task.Supervisor, name: RintoPMO.TaskSupervisor},
      {Oban, Application.fetch_env!(:rinto_pmo, Oban)},
      {DNSCluster, query: Application.get_env(:rinto_pmo, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: RintoPMO.PubSub},
      RintoPMO.OSProcess.Supervisor,
      RintoPMO.MulticaChat.Realtime,
      RintoPMO.Documents.Session.Supervisor,
      # The dependency edges, held in memory so the cycle check never queries.
      # After the Repo, because it loads from it on start.
      RintoPMO.Tasks.DependencyGraph
    ]

    children =
      if Application.get_env(:rinto_pmo, RintoPMO.MulticaChat.AgentSync, true) do
        children ++ [RintoPMO.MulticaChat.AgentSync]
      else
        children
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: RintoPMO.Supervisor)
  end
end
