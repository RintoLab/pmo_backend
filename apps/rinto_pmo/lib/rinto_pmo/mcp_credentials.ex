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
  @eligible_sources [:human, :multica]

  @spec authenticate(term()) :: {:ok, authorization()} | {:error, :unauthorized}
  def authenticate(@prefix <> secret = token) when byte_size(secret) == @secret_size do
    digest = digest(token)

    query =
      from(credential in Credential,
        join: actor in assoc(credential, :actor),
        as: :recipient,
        where: credential.digest == ^digest and is_nil(credential.revoked_at),
        select: %{
          credential_id: credential.id,
          actor: actor,
          capability_keys: credential.capability_keys
        }
      )
      |> eligible_recipient()

    case Repo.one(query, @private_query) do
      nil -> {:error, :unauthorized}
      authorization -> {:ok, authorization}
    end
  end

  def authenticate(_token), do: {:error, :unauthorized}

  @spec eligible_actors() :: [Actor.t()]
  def eligible_actors do
    from(a in Actor, as: :recipient, order_by: [asc: a.name, asc: a.id])
    |> eligible_recipient()
    |> Repo.all()
  end

  @doc "Public lifecycle status, including a recipient who has since become unavailable."
  @spec status(Credential.t()) :: :active | :actor_unavailable | :revoked
  def status(%Credential{revoked_at: %DateTime{}}), do: :revoked

  def status(%Credential{actor: %Actor{source: source, enabled: true, archived_at: nil}})
      when source in @eligible_sources,
      do: :active

  def status(%Credential{}), do: :actor_unavailable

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
    from(a in Actor, as: :recipient, where: a.id == ^id, lock: "FOR SHARE")
    |> eligible_recipient()
    |> Repo.one()
  end

  defp eligible_recipient(query) do
    where(
      query,
      [recipient: actor],
      actor.source in @eligible_sources and actor.enabled and is_nil(actor.archived_at)
    )
  end

  @doc "Replaces the already validated grant set without changing the credential's identity."
  @spec replace_capabilities(Actor.t(), term(), [String.t()]) ::
          {:ok, Credential.t()} | {:error, :not_found}
  def replace_capabilities(%Actor{source: :human}, id, capability_keys) do
    Repo.transact(fn ->
      with {:ok, id} <- parse_id(id),
           actor_id when not is_nil(actor_id) <-
             id |> unrevoked_credential() |> select([c], c.actor_id) |> Repo.one(@private_query),
           %Actor{} = actor <- lock_eligible_actor(actor_id) do
        update_capabilities(id, actor, Enum.sort(capability_keys))
      else
        _inactive -> {:error, :not_found}
      end
    end)
  end

  defp update_capabilities(id, actor, keys) do
    # Check revoked_at in the write too: a concurrent revocation must not be overwritten.
    id
    |> unrevoked_credential()
    |> select([c], struct(c, [:id, :actor_id, :capability_keys, :inserted_at, :revoked_at]))
    |> Repo.update_all([set: [capability_keys: keys]], @private_query)
    |> case do
      {1, [credential]} -> {:ok, %{credential | actor: actor}}
      {0, []} -> {:error, :not_found}
    end
  end

  @spec revoke(Actor.t(), term()) :: :ok | {:error, :not_found}
  def revoke(%Actor{source: :human, id: revoker}, id) do
    with {:ok, id} <- parse_id(id),
         {1, _} <-
           id
           |> unrevoked_credential()
           |> Repo.update_all(
             [set: [digest: nil, revoked_at: DateTime.utc_now(), revoked_by_id: revoker]],
             @private_query
           ) do
      :ok
    else
      _missing -> {:error, :not_found}
    end
  end

  defp unrevoked_credential(id),
    do: from(c in Credential, where: c.id == ^id and is_nil(c.revoked_at))

  defp parse_id(id) when is_binary(id) and byte_size(id) == 36, do: UUIDv7.cast(id)
  defp parse_id(_id), do: :error

  defp digest(token), do: :crypto.hash(:sha256, token)
end
