defmodule RintoPMO.Setup do
  @moduledoc """
  What "set up" means for a database nobody has used yet.

  The token cannot supply somebody for requests to be answered as.
  A server with a configured token but no human refuses requests with
  `human_actor_missing`.

  ## Why it is not a Mix task

  It is run from two places that have nothing in common. A developer runs
  `mix rinto.actors.setup_human`; a deployment runs
  `RintoPMO.Release.setup_human/1`, in a release, which has no Mix in it at
  all. So the work lives here and the callers print, with `describe/1` shared
  between them -- two entry points saying different things about the same
  outcome is how one of them ends up lying.
  """

  alias RintoPMO.Actors
  alias RintoPMO.Actors.Actor

  @type human_outcome ::
          {:created, Actor.t()}
          | {:present, Actor.t()}
          | {:error, Ecto.Changeset.t()}

  @doc "Creates the sole human profile unless it already exists."
  @spec ensure_human(String.t() | nil) :: human_outcome()
  def ensure_human(name \\ nil) do
    case Actors.get_unique_human() do
      {:ok, human} -> {:present, human}
      {:error, :human_actor_not_found} -> create_human(name || default_name())
    end
  end

  @doc """
  The name a human is created with when the caller names nobody.

  `RINTO_OWNER_NAME` first, because the caller that names nobody is usually the
  deploy: it runs `RintoPMO.Release.setup_human/1` on every deploy, and taking
  the name from the environment is what keeps a shell from having to interpolate
  it into an Elixir string. `$USER` behind it, for `mix rinto.actors.setup_human`
  on somebody's own machine.
  """
  @spec default_name() :: String.t()
  def default_name do
    System.get_env("RINTO_OWNER_NAME") ||
      Application.get_env(:rinto_pmo, :owner_name) ||
      System.get_env("USER") ||
      "Me"
  end

  @doc """
  One line saying what happened, for whichever of the two callers is printing.
  """
  @spec describe(human_outcome()) :: String.t()
  def describe({:present, %Actor{} = human}),
    do: "human actor #{human.name} (#{human.id}) is already there"

  def describe({:created, %Actor{} = human}),
    do: "created human actor #{human.name} (#{human.id})"

  def describe({:error, %Ecto.Changeset{} = changeset}),
    do: "failed: #{inspect(changeset.errors)}"

  defp create_human(name) do
    case Actors.create_actor(%{kind: :human, name: name}) do
      {:ok, human} -> {:created, human}
      {:error, changeset} -> {:error, changeset}
    end
  end
end
