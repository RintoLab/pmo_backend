{:ok, _started_apps} = Application.ensure_all_started(:ex_machina)

{:ok, _fixture} = RintoPMOWeb.MCP.FixtureServer.start_link()

ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(RintoPMO.Repo, :manual)
