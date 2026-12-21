defmodule RintoPMO.Reviews.Authority do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.{Actors, MCPCredentials, Repo}
  alias RintoPMO.Actors.Actor

  # Both input tuples are built by the authenticated entry, never from params.
  def read({:web, actor_id, generation}) do
    case Actors.get_owner() do
      %Actor{id: ^actor_id} = actor -> web(actor, generation)
      _ -> {:error, :unauthorized}
    end
  end

  def read({:mcp, actor_id, credential_id, published}) do
    with {:ok, keys} <- MCPCredentials.current_business_keys(credential_id, actor_id) do
      {:ok, %{actor_id: actor_id, keys: effective(keys, published)}}
    end
  end

  def lock_caller(repo, caller) do
    true = repo.in_transaction?()
    actor_id = elem(caller, 1)

    case repo.one(from a in Actor, where: a.id == ^actor_id, lock: "FOR SHARE") do
      %Actor{enabled: true, archived_at: nil} = actor -> lock_channel(repo, actor, caller)
      _ -> {:error, :unauthorized}
    end
  end

  defp lock_channel(_repo, actor, {:web, _, generation}), do: web(actor, generation)

  defp lock_channel(repo, %Actor{source: source} = actor, {:mcp, _, credential_id, published})
       when source in [:human, :multica] do
    with {:ok, keys} <- MCPCredentials.lock_business_keys(repo, credential_id, actor.id) do
      {:ok, %{actor_id: actor.id, actor: actor, keys: effective(keys, published)}}
    end
  end

  defp lock_channel(_, _, _), do: {:error, :unauthorized}

  defp web(%Actor{source: :human, enabled: true, archived_at: nil} = actor, generation)
       when is_binary(generation) do
    if Actors.actor_token_generation() == generation,
      do: {:ok, %{actor_id: actor.id, actor: actor, keys: :web}},
      else: {:error, :unauthorized}
  end

  defp web(_, _), do: {:error, :unauthorized}

  defp effective(keys, published), do: Enum.filter(keys, &MapSet.member?(published, &1))

  def allowed?(%{keys: :web}, _key), do: true
  def allowed?(%{keys: keys}, key), do: key in keys

  def need(auth, key), do: if(allowed?(auth, key), do: :ok, else: {:error, :forbidden})

  def write(caller, action, operation) do
    result =
      Repo.transact(fn repo ->
        with {:ok, auth} <- lock_caller(repo, caller),
             :ok <- need(auth, action),
             do: operation.(repo, auth)
      end)

    case result do
      {:ok, {outcome, receipt, visible?}} when outcome in [:changed, :unchanged] ->
        with {:ok, auth} <- read(caller), :ok <- need(auth, action), true <- visible?.(auth) do
          {:ok, receipt}
        else
          _ when outcome == :changed -> {:ok, %{result: "committed"}}
          _ -> {:error, :forbidden}
        end

      error ->
        error
    end
  end
end
