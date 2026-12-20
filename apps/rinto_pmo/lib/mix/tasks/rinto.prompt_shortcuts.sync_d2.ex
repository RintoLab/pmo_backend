defmodule Mix.Tasks.Rinto.PromptShortcuts.SyncD2 do
  @shortdoc "Refreshes installed Document D2 shortcut defaults without seeding or deleting rows"
  @moduledoc """
  Updates only the existing affected preset defaults. Compares against the
  stored default under the shortcut row lock. Customized prompts and names
  stay intact; a deleted or unrelated shortcut is never touched.
  """
  use Mix.Task

  alias RintoPMO.PromptShortcuts.Presets

  @impl Mix.Task
  def run([]) do
    Mix.Task.run("app.start")

    case Presets.sync_d2_existing() do
      {:ok, outcomes} -> Enum.each(outcomes, &Mix.shell().info(Presets.describe(&1)))
      {:error, {key, changeset}} -> Mix.raise(Presets.describe({:error, key, changeset}))
    end
  end

  def run(_), do: Mix.raise("mix rinto.prompt_shortcuts.sync_d2 accepts no arguments")
end
