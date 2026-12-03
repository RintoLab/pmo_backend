defmodule RintoPMO.Release do
  @moduledoc """
  The commands a deployment needs, for a release that has no Mix in it.

      bin/rinto_pmo eval 'RintoPMO.Release.migrate()'
      bin/rinto_pmo eval 'RintoPMO.Release.setup_human("Kenton")'
      bin/rinto_pmo eval 'RintoPMO.Release.rollback(RintoPMO.Repo, 20260813035152)'

  `mix ecto.migrate` is a Mix task, and Mix is a build tool that is not shipped
  in a release. These do the same work through `Ecto.Migrator` instead.

  ## Why `eval` rather than a `start` hook

  Migrating on boot would run once per node and race itself the first time
  there are two, and a migration that fails would take the application down
  with it rather than stopping the deployment. `eval` starts the repository,
  does the one thing, and exits -- so a deploy script can refuse to restart the
  service when it fails.
  """

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Bot, CredentialMigration}
  alias RintoPMO.PromptShortcuts.Presets

  @app :rinto_pmo

  @doc """
  Runs every migration that has not been run.

  Creating the database is deliberately not here. It is done once, by hand, on
  the database server -- which keeps `CREATEDB` out of the role this connects
  with. A database that does not exist fails here, on `schema_migrations`.
  """
  @spec migrate() :: :ok
  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _result, _apps} =
        Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    :ok
  end

  @doc """
  Rolls `repo` back to `version`.
  """
  @spec rollback(module(), integer()) :: :ok
  def rollback(repo, version) do
    load_app()

    {:ok, _result, _apps} =
      Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))

    :ok
  end

  @doc """
  Creates the human this installation belongs to, and the default project.

  The release counterpart of `mix rinto.actors.setup_human`, and the same work:
  see `RintoPMO.Setup`. Run once against a fresh database -- a server whose
  `RINTO_TOKEN` is right but which has no human answers every request with
  `human_actor_missing`.
  """
  @spec setup_human(String.t() | nil) :: :ok
  def setup_human(name \\ nil) do
    load_app()

    {:ok, _result, _apps} =
      Ecto.Migrator.with_repo(RintoPMO.Repo, fn _repo ->
        IO.puts(RintoPMO.Setup.describe(RintoPMO.Setup.ensure_default_project()))
        IO.puts(RintoPMO.Setup.describe(RintoPMO.Setup.ensure_human(name)))
      end)

    :ok
  end

  @doc """
  Writes the prompt shortcuts this system ships with.

  Safe to run on every deploy, and meant to be: a shortcut nobody has edited
  takes the new wording, an edited one keeps its own and gets the new default
  as what "reset" will hand it, one somebody deleted comes back, and one this
  release no longer carries is deleted. See `RintoPMO.PromptShortcuts.Presets`
  for the rule in full.

  Run by hand for that last reason. On boot, resurrecting a deleted row would
  be a bug; in a deploy script it is why the command is being run.
  """
  @spec seed_prompt_shortcuts() :: :ok
  def seed_prompt_shortcuts do
    load_app()

    {:ok, _result, _apps} =
      Ecto.Migrator.with_repo(RintoPMO.Repo, fn _repo ->
        for outcome <- Presets.seed() do
          IO.puts(Presets.describe(outcome))
        end
      end)

    :ok
  end

  @doc """
  One-off Feishu credential conversion with the service stopped. The argument
  is the path of the original restricted key file, not the key itself.
  """
  @spec convert_feishu_credentials(CredentialMigration.direction(), Path.t() | nil) :: :ok
  def convert_feishu_credentials(direction, key_file) do
    load_app()

    {:ok, result, _apps} =
      Ecto.Migrator.with_repo(RintoPMO.Repo, fn _repo ->
        CredentialMigration.run(direction, key_file)
      end)

    case result do
      {:ok, %{bots: bots, registrations: sessions}} ->
        IO.puts(
          "Verified Feishu credential format (#{bots} bots, #{sessions} sessions converted)."
        )

        :ok

      {:error, reason} ->
        raise "Feishu credential conversion aborted: #{reason}"
    end
  end

  @doc """
  Runs a foreground card-click consumer for one ready bot, next to its PMO
  endpoint. Only the bot UUID goes on the command line; see KNOWLEDGE_LIBRARY.md.
  """
  @spec listen_for_knowledge_approvals(String.t()) :: no_return()
  def listen_for_knowledge_approvals(bot_id) do
    load_app()

    {:ok, config, _apps} =
      Ecto.Migrator.with_repo(RintoPMO.Repo, fn _repo ->
        with {:ok, %{state: "ready", challenge_id: nil} = bot} <- Notify.bot(bot_id),
             {:ok, secret} <- Bot.credential(bot) do
          %{app_id: bot.app_id, brand: bot.brand, secret: secret}
        else
          _ -> raise "Approval listener requires a ready, bound bot"
        end
      end)

    script = Application.app_dir(:rinto_pmo, "priv/notify/approval-listener.cjs")
    node = System.find_executable("node") || raise "Approval listener requires Node.js"

    port =
      Port.open({:spawn_executable, node}, [:binary, :exit_status, {:line, 128}, args: [script]])

    http_port = System.get_env("PORT", "4000") |> String.to_integer()
    Port.command(port, Jason.encode!(Map.put(config, :port, http_port)) <> "\n")
    await_approval_listener(port)
  end

  defp await_approval_listener(port) do
    receive do
      {^port, {:data, {:eol, "ready"}}} ->
        IO.puts("Feishu approval listener ready")
        await_approval_listener(port)

      {^port, {:exit_status, _}} ->
        raise "Feishu approval listener disconnected"
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  # `:ssl` is started even though nothing here obviously needs it: a
  # `DATABASE_URL` with TLS on it -- which is most managed Postgres -- fails
  # inside Postgrex with an error that says nothing about a missing
  # application. This is what `mix phx.gen.release` generates, for that reason.
  #
  # The application itself is only loaded, not started:
  # `Ecto.Migrator.with_repo/2` starts the repository and what it needs, and
  # nothing here wants the endpoint listening or the agent supervisor running.
  defp load_app do
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
