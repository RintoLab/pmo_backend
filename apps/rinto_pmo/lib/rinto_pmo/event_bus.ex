defmodule RintoPMO.EventBus do
  @moduledoc """
  Event admission. A receipt acknowledges storage, not routing or delivery.
  Intranet webhooks require a saved inbound address and explicit protocol markers.

  An authenticated external adapter supplies its verified source separately.
  Configure `:external_events` under this module as a map from {source, type}
  to a module implementing valid_payload?/1. No external types are enabled by
  default. Validators receive JSON objects (binary keys).
  """
  import Ecto.Query

  alias RintoPMO.EventBus.{
    AgentNotification,
    Gitea,
    GiteaContext,
    InboundProtocol,
    InboundWebhooks,
    ProcessEvent,
    Receipt,
    Status
  }

  alias RintoPMO.References.{Reference, Web}
  alias RintoPMO.Repo

  @type admission ::
          {:ok, %{receipt_id: Ecto.UUID.t(), duplicate: boolean()}}
          | {:error, atom() | {:invalid_fields, map()}}

  # Knowledge writes already own the outer transaction; the receipt and job
  # are an outbox for that commit, not a second best-effort submission.
  @knowledge_types ~w(
    habit.revision_proposed habit.revision_decided habit.updated habit.exploration_requested
    fact.revision_proposed fact.revision_decided fact.updated fact.exploration_requested
    skill.created skill.updated skill.source_review_needed
  )

  @resource_exploration_types ~w(fact.resource_exploration_requested habit.resource_exploration_requested)
  @requirement_change_types ~w(requirement.created requirement.updated requirement.archived)
  @requirement_types ["requirement.status_changed" | @requirement_change_types]

  def requirement_types, do: @requirement_types
  def knowledge_types, do: @knowledge_types
  def resource_exploration_types, do: @resource_exploration_types

  def record_resource_exploration(kind, id, actor_id, guidance) when kind in [:fact, :habit] do
    true = Repo.in_transaction?()

    persist("pmo", Ecto.UUID.generate(), "#{kind}.resource_exploration_requested", %{
      "resource_id" => id,
      "target_actor_id" => actor_id,
      "guidance" => guidance
    })
  end

  def record_knowledge(event_id, type, payload) when type in @knowledge_types do
    true = Repo.in_transaction?()
    with {:ok, _receipt} <- persist("pmo", event_id, type, payload), do: :ok
  end

  @reserved_types Gitea.event_types() ++ ~w(agent.notification conversation.stage_completed)
  @spec submit_verified(String.t(), map()) :: admission()
  def submit_verified(source, %{"type" => type})
      when source in ["gitea", "multica"] or type in @reserved_types,
      do: {:error, :unknown_event}

  def submit_verified(source, %{"type" => type, "event_id" => id, "payload" => payload}) do
    validators =
      Keyword.get(Application.get_env(:rinto_pmo, __MODULE__, []), :external_events, %{})

    with {:ok, validator} <- Map.fetch(validators, {source, type}),
         true <- is_map(payload) and json?(payload) and validator.valid_payload?(payload) do
      admit("external/" <> source, id, type, payload)
    else
      :error -> {:error, :unknown_event}
      false -> {:error, :invalid_payload}
    end
  end

  def submit_verified(_, _), do: {:error, :invalid_envelope}

  # Called inside the document transaction. Neither the fact nor its routing job
  # can become visible if the document operation (including a batch) rolls back.
  def record_document(type, %{"document_id" => id} = payload)
      when type in ["document.created", "document.updated", "document.published"] do
    true = Repo.in_transaction?()

    links =
      %Reference{type: "document", key: id}
      |> Web.addresses()
      |> Map.take([:uri, :web_url])
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)

    payload = Map.merge(payload, links)
    with {:ok, _receipt} <- persist("pmo", Ecto.UUID.generate(), type, payload), do: :ok
  end

  def record_requirement_change(type, payload) when type in @requirement_change_types do
    record_requirement(Ecto.UUID.generate(), type, payload)
  end

  def record_requirement_status(event_id, payload) do
    record_requirement(event_id, "requirement.status_changed", payload)
  end

  defp record_requirement(event_id, type, payload) do
    true = Repo.in_transaction?()
    with {:ok, _receipt} <- persist("pmo", event_id, type, payload), do: :ok
  end

  defp submit_agent(
         webhook_id,
         %{"source" => "multica", "type" => type, "event_id" => id, "payload" => payload} =
           envelope
       )
       when map_size(envelope) == 4 and is_binary(id) and is_binary(type) do
    cond do
      String.trim(id) == "" -> {:error, :invalid_fields}
      type != "agent.notification" -> {:error, :unknown_event}
      true -> admit_agent(webhook_id, id, payload)
    end
  end

  defp submit_agent(_, _), do: {:error, :invalid_fields}

  defp admit_agent(webhook_id, id, payload) do
    result =
      if json?(payload), do: AgentNotification.validate(payload), else: {:error, :invalid_json}

    case result do
      :ok -> admit("external/multica", id, "agent.notification", payload, {webhook_id, nil})
      {:error, reason} -> {:error, {:invalid_fields, %{card: reason}}}
    end
  end

  @doc "Uses the address for routing and the incoming event header to identify the provider."
  @spec submit_inbound(String.t(), [{String.t(), String.t()}], map()) :: admission() | :ignored
  def submit_inbound(webhook_id, headers, body) do
    with {:ok, webhook} <- InboundWebhooks.fetch(webhook_id) do
      case InboundProtocol.identify(headers, body) do
        :multica -> submit_agent(webhook.id, body)
        :gitea -> submit_gitea_event(webhook.id, headers, body)
        other -> other
      end
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :admission_unavailable}
  end

  defp submit_gitea_event(id, headers, body) do
    with {:ok, event} <- Gitea.parse(headers, body) do
      key = :sha256 |> :crypto.hash("#{id}:#{event.key}") |> Base.encode16(case: :lower)
      context = &GiteaContext.normalize(body, event.payload, &1)
      admit("external/gitea", key, event.type, event.payload, {id, context})
    end
  end

  defdelegate lookup(key), to: Status

  defp admit(source, id, type, payload, gitea \\ nil)

  defp admit(source, id, type, payload, gitea)
       when is_binary(id) and byte_size(id) in 1..512 do
    cond do
      not valid_text?(id) -> {:error, :invalid_event_id}
      # A nested transaction could return a receipt that the outer caller rolls back.
      Repo.in_transaction?() -> {:error, :admission_unavailable}
      true -> persist(source, id, type, payload, gitea)
    end
  end

  defp admit(_, _, _, _, _), do: {:error, :invalid_event_id}

  defp persist(source, id, type, payload, gitea \\ nil) do
    attrs =
      %{
        id: Ecto.UUID.generate(),
        source: source,
        event_id: id,
        type: type,
        payload: payload,
        accepted_at: DateTime.utc_now()
      }
      |> receipt_attrs(gitea)

    Repo.transact(fn ->
      with :ok <- lock_ingress(attrs[:inbound_webhook_id]), do: insert_receipt(attrs, gitea)
    end)
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :admission_unavailable}
  end

  defp receipt_attrs(attrs, nil), do: Map.put(attrs, :digest, digest(attrs.type, attrs.payload))

  defp receipt_attrs(attrs, {id, nil}) do
    attrs |> receipt_attrs(nil) |> Map.put(:inbound_webhook_id, id)
  end

  defp receipt_attrs(attrs, {id, normalize}) do
    context = normalize.(:native)

    Map.merge(attrs, %{
      inbound_webhook_id: id,
      card_version: 3,
      card_context: context,
      digest: card_digest(attrs.type, attrs.payload, context)
    })
  end

  defp lock_ingress(nil), do: :ok

  defp lock_ingress(id) do
    with {:ok, _} <- InboundWebhooks.lock_for_admission(id), do: :ok
  end

  # The conflict predicate and the subsequent READ COMMITTED statement must
  # select the same domain. Old Gitea hashes already contain the address.
  defp insert_receipt(attrs, context) do
    {target, domain} = domain(attrs)

    # SQL debug logging includes bound values, including the complete Agent card.
    case Repo.insert_all(Receipt, [attrs],
           on_conflict: :nothing,
           conflict_target: target,
           log: false
         ) do
      {1, _} -> enqueue(attrs.id)
      {0, _} -> replay(domain, attrs, context)
    end
  end

  defp domain(%{inbound_webhook_id: id, source: source}) when source != "external/gitea" do
    {{:unsafe_fragment,
      "(inbound_webhook_id, source, event_id) WHERE inbound_webhook_id IS NOT NULL AND source <> 'external/gitea'"},
     from(r in Receipt, where: r.inbound_webhook_id == ^id and r.source != "external/gitea")}
  end

  defp domain(_) do
    {{:unsafe_fragment,
      "(source, event_id) WHERE inbound_webhook_id IS NULL OR source = 'external/gitea'"},
     from(r in Receipt, where: is_nil(r.inbound_webhook_id) or r.source == "external/gitea")}
  end

  defp enqueue(id) do
    case Oban.insert(ProcessEvent.new(%{receipt_id: id})) do
      {:ok, job} ->
        {1, _} = Repo.update_all(from(r in Receipt, where: r.id == ^id), set: [job_id: job.id])
        {:ok, %{receipt_id: id, duplicate: false}}

      {:error, _} ->
        {:error, :admission_unavailable}
    end
  end

  defp replay(domain, attrs, context) do
    original = Repo.get_by(domain, source: attrs.source, event_id: attrs.event_id)

    cond do
      is_nil(original) ->
        {:error, :admission_unavailable}

      original.inbound_webhook_id not in [nil, attrs[:inbound_webhook_id]] ->
        {:error, :idempotency_conflict}

      original.digest == replay_digest(original, attrs, context) ->
        {:ok, %{receipt_id: original.id, duplicate: true}}

      true ->
        {:error, :idempotency_conflict}
    end
  end

  defp replay_digest(%Receipt{card_version: 3}, attrs, _gitea), do: attrs.digest

  defp replay_digest(
         %Receipt{card_version: 2, card_browser_base: base},
         attrs,
         {_, normalize}
       ),
       do: card_digest(attrs.type, attrs.payload, normalize.(base))

  defp replay_digest(_original, attrs, _gitea), do: digest(attrs.type, attrs.payload)

  defp card_digest(type, payload, context) do
    :crypto.hash(
      :sha256,
      Jason.encode_to_iodata!([2, type, canonical(payload), canonical(context)])
    )
  end

  # V1: deterministic map ordering, list order preserved; no transport metadata.
  defp digest(type, payload) do
    :crypto.hash(:sha256, Jason.encode_to_iodata!([1, type, canonical(payload)]))
  end

  defp canonical(map) when is_map(map) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, value} -> {key, canonical(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(value), do: value

  defp json?(map) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {k, v} -> is_binary(k) and valid_text?(k) and json?(v) end)

  defp json?(list) when is_list(list), do: Enum.all?(list, &json?/1)

  defp json?(value) when is_binary(value), do: valid_text?(value)
  defp json?(value), do: is_number(value) or value in [nil, true, false]

  defp valid_text?(value), do: String.valid?(value) and not String.contains?(value, <<0>>)
end
