{:ok, _started_apps} = Application.ensure_all_started(:ex_machina)

# See the note in the rinto_pmo suite: cleared once, never from inside a test.
File.rm_rf!(RintoPMO.Attachments.Storage.root())

# Focused toolsets remain useful for in-process registry and guide tests,
# but are not started by the application or exposed over HTTP.
focused_servers =
  for toolset <- [:architect, :pm, :dev], do: RintoPMOWeb.MCP.Toolsets.server(toolset)

{:ok, _focused_servers} = Supervisor.start_link(focused_servers, strategy: :one_for_one)

ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(RintoPMO.Repo, :manual)
