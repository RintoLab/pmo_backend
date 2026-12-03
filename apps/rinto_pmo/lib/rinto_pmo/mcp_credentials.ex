defmodule RintoPMO.MCPCredentials do
  @moduledoc "Per-credential MCP grants. Invalidation is committed in the database, not in a session."

  use RintoPMO, :context

  alias RintoPMO.Actors.Actor
  alias RintoPMO.MCPCredentials.Credential

  @type authorization :: %{
          credential_id: UUIDv7.t(),
          actor: Actor.t(),
          capability_keys: [String.t()]
        }

  # SQL instrumentation includes bound parameters. None of these queries should publish
  # those parameters, even though the bearer itself never reaches the repository.
  @private_query [log: false, telemetry_event: nil]
  @prefix "pmo_mcp_"
  @secret_size 43

  @spec authenticate(term()) :: {:ok, authorization()} | {:error, :unauthorized}
  def authenticate(@prefix <> secret = token) when byte_size(secret) == @secret_size do
    digest = digest(token)

    query =
      from credential in Credential,
        join: actor in assoc(credential, :actor),
        where: credential.digest == ^digest and is_nil(credential.revoked_at),
        where: actor.source == :multica and actor.enabled and is_nil(actor.archived_at),
        select: %{
          credential_id: credential.id,
          actor: actor,
          capability_keys: credential.capability_keys
        }

    case Repo.one(query, @private_query) do
      nil -> {:error, :unauthorized}
      authorization -> {:ok, authorization}
    end
  end

  def authenticate(_token), do: {:error, :unauthorized}

  @spec eligible_agents() :: [Actor.t()]
  def eligible_agents do
    Actor
    |> where([a], a.source == :multica and a.enabled and is_nil(a.archived_at))
    |> order_by([a], asc: a.name, asc: a.id)
    |> Repo.all()
  end

  @spec list() :: [Credential.t()]
  def list do
    from(c in Credential,
      join: a in assoc(c, :actor),
      order_by: [desc: c.inserted_at, desc: c.id],
      preload: [actor: a],
      select: struct(c, [:id, :actor_id, :capability_keys, :inserted_at, :revoked_at])
    )
    |> Repo.all(@private_query)
  end

  @doc "Stores an already validated canonical capability set, with its issuing human."
  @spec issue(Actor.t(), term(), [String.t()]) ::
          {:ok, Credential.t(), String.t()} | {:error, :ineligible_actor}
  def issue(%Actor{source: :human, id: issuer}, actor_id, capability_keys) do
    Repo.transact(fn ->
      with {:ok, id} <- parse_id(actor_id),
           %Actor{} = actor <- lock_eligible_actor(id) do
        token = @prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

        credential =
          Repo.insert!(
            %Credential{
              actor_id: actor.id,
              issued_by_id: issuer,
              digest: digest(token),
              capability_keys: Enum.sort(capability_keys)
            },
            @private_query
          )

        {:ok, {%{credential | actor: actor, digest: nil}, token}}
      else
        _ineligible -> {:error, :ineligible_actor}
      end
    end)
    |> case do
      {:ok, {credential, token}} -> {:ok, credential, token}
      error -> error
    end
  end

  defp lock_eligible_actor(id) do
    Repo.one(
      from a in Actor,
        where: a.id == ^id and a.source == :multica and a.enabled and is_nil(a.archived_at),
        lock: "FOR SHARE"
    )
  end

  @spec revoke(Actor.t(), term()) :: :ok | {:error, :not_found}
  def revoke(%Actor{source: :human, id: revoker}, id) do
    with {:ok, id} <- parse_id(id),
         {1, _} <-
           from(c in Credential, where: c.id == ^id and is_nil(c.revoked_at))
           |> Repo.update_all(
             [set: [digest: nil, revoked_at: DateTime.utc_now(), revoked_by_id: revoker]],
             @private_query
           ) do
      :ok
    else
      _missing -> {:error, :not_found}
    end
  end

  defp parse_id(id) when is_binary(id) and byte_size(id) == 36, do: UUIDv7.cast(id)
  defp parse_id(_id), do: :error

  defp digest(token), do: :crypto.hash(:sha256, token)
end
