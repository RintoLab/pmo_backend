defmodule RintoPMO.MCPCredentials do
  @moduledoc "Per-credential MCP grants. Invalidation is committed in the database, not in a session."

  use RintoPMO, :context

  alias RintoPMO.Actors.Actor
  alias RintoPMO.MCPCredentials.{Credential, GrantChange, Grants}

  @public_fields ~w(id actor_id capability_keys grant_revision inserted_at revoked_at)a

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

  @doc false
  def current_grant(credential_id, actor_id, capability) do
    row =
      from(c in Credential,
        join: a in assoc(c, :actor),
        as: :recipient,
        where: c.id == ^credential_id and c.actor_id == ^actor_id and is_nil(c.revoked_at),
        select: {c.grant_revision, c.capability_keys}
      )
      |> eligible_recipient()
      |> Repo.one(@private_query)

    case row do
      nil ->
        {:error, :unauthorized}

      {revision, keys} ->
        if capability in Grants.canonical(keys), do: {:ok, revision}, else: {:error, :forbidden}
    end
  end

  @doc false
  def lock_business_keys(repo, credential_id, actor_id) do
    true = repo.in_transaction?()

    from(c in Credential,
      where: c.id == ^credential_id and c.actor_id == ^actor_id and is_nil(c.revoked_at),
      select: c.capability_keys,
      lock: "FOR SHARE"
    )
    |> repo.one(@private_query)
    |> business_keys()
  end

  @doc false
  def current_business_keys(credential_id, actor_id) do
    from(c in Credential,
      join: a in assoc(c, :actor),
      as: :recipient,
      where: c.id == ^credential_id and c.actor_id == ^actor_id and is_nil(c.revoked_at),
      select: c.capability_keys
    )
    |> eligible_recipient()
    |> Repo.one(@private_query)
    |> business_keys()
  end

  defp business_keys(nil), do: {:error, :unauthorized}
  defp business_keys(keys), do: {:ok, Grants.canonical(keys)}

  @doc false
  def lock_document_update_grant(repo, credential_id, actor) do
    true = repo.in_transaction?()

    keys =
      repo.one(
        from(c in Credential,
          where: c.id == ^credential_id and c.actor_id == ^actor.id and is_nil(c.revoked_at),
          select: c.capability_keys,
          lock: "FOR SHARE"
        ),
        @private_query
      )

    if actor.source in @eligible_sources and is_list(keys) and
         "tool:document-update_content" in Grants.canonical(keys),
       do: :ok,
       else: {:error, {:forbidden, %{}}}
  end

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
      select: struct(c, ^@public_fields)
    )
    |> Repo.all(@private_query)
  end

  @doc "Issue only after checking the submitted snapshot and the current owner."
  def issue(%Actor{source: :human, id: issuer}, request, catalog) do
    Repo.transact(fn ->
      with :ok <- Grants.validate(request, catalog),
           {:ok, actor_id} <- recipient_id(request.actor_id),
           {:ok, actor} <- lock_actors(issuer, actor_id) do
        token = @prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

        credential =
          Repo.insert!(
            %Credential{
              actor_id: actor.id,
              issued_by_id: issuer,
              digest: digest(token),
              capability_keys: Enum.sort(request.capability_keys)
            },
            @private_query
          )

        audit(credential, issuer, "issue", [])
        {:ok, {%{credential | actor: actor, digest: nil}, token}}
      end
    end)
    |> case do
      {:ok, {credential, token}} -> {:ok, credential, token}
      error -> error
    end
  end

  defp recipient_id(value) do
    case parse_id(value) do
      :error -> {:error, :ineligible_actor}
      id -> id
    end
  end

  defp lock_actors(manager, recipient) do
    actors =
      from(a in Actor,
        where: a.id in ^[manager, recipient],
        order_by: a.id,
        lock: "FOR SHARE"
      )
      |> Repo.all(@private_query)
      |> Map.new(&{&1.id, &1})

    case {actors[manager], actors[recipient]} do
      {%Actor{source: :human}, %Actor{source: source, enabled: true, archived_at: nil} = actor}
      when source in @eligible_sources ->
        {:ok, actor}

      {%Actor{source: :human}, _} ->
        {:error, :ineligible_actor}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp eligible_recipient(query) do
    where(
      query,
      [recipient: actor],
      actor.source in @eligible_sources and actor.enabled and is_nil(actor.archived_at)
    )
  end

  @doc "Check both the grant snapshot and the exact proposed replacement under lock."
  def replace_capabilities(%Actor{source: :human, id: manager}, id, request, catalog) do
    Repo.transact(fn ->
      with :ok <- Grants.validate(request, catalog),
           {:ok, id} <- target_id(id, request),
           {:ok, credential} <- lock_target(id, manager, request),
           {:ok, keys} <- Grants.replacement(credential, request, catalog) do
        replace(credential, keys, manager, request.intent)
      end
    end)
  end

  defp target_id(value, request) do
    case parse_id(value) do
      :error when request.legacy -> {:error, :not_found}
      :error -> {:error, :invalid_mcp_token_update_request}
      id -> id
    end
  end

  defp lock_target(id, manager, request) do
    query = unrevoked_credential(id)
    # Read only the immutable recipient first. Take actor locks in the same
    # order as issuance, then re-read all grant data under the credential lock.
    actor_id = Repo.one(select(query, [c], c.actor_id), @private_query)
    locked = query |> lock("FOR UPDATE") |> select([c], struct(c, ^@public_fields))

    with {:ok, actor} <- lock_actors(manager, actor_id),
         %Credential{actor_id: ^actor_id} = row <- Repo.one(locked, @private_query) do
      {:ok, %{row | actor: actor}}
    else
      {:error, :unauthorized} = error -> error
      _ -> {:error, if(request.legacy, do: :not_found, else: :grant_target_unavailable)}
    end
  end

  # The seven pre-rename spellings may converge without a logical grant change.
  # Never normalize on read or treat that convergence as a new authorization.
  defp replace(credential, :unchanged, _, _) do
    keys = Grants.canonical(credential.capability_keys)

    if keys == credential.capability_keys do
      {:ok, credential}
    else
      credential
      |> Ecto.Changeset.change(capability_keys: Enum.sort(keys))
      |> Repo.update(@private_query)
    end
  end

  defp replace(credential, keys, manager, intent) do
    query =
      credential.id
      |> unrevoked_credential()
      |> where(
        [c],
        c.actor_id == ^credential.actor_id and c.grant_revision == ^credential.grant_revision
      )
      |> select([c], struct(c, ^@public_fields))

    case Repo.update_all(
           query,
           [set: [capability_keys: keys], inc: [grant_revision: 1]],
           @private_query
         ) do
      {1, [updated]} ->
        audit(updated, manager, intent, credential.capability_keys)
        {:ok, %{updated | actor: credential.actor}}

      _ ->
        {:error, :mcp_token_store_unavailable}
    end
  end

  defp audit(credential, manager, intent, previous) do
    Repo.insert!(
      %GrantChange{
        credential_id: credential.id,
        grant_revision: credential.grant_revision,
        actor_id: credential.actor_id,
        manager_id: manager,
        intent: intent,
        previous_keys: previous,
        capability_keys: credential.capability_keys
      },
      @private_query
    )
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
