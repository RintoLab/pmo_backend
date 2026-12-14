defmodule RintoPMO.EventBus do
  @moduledoc """
  Event admission. A receipt acknowledges storage, not routing or delivery.
  Intranet webhooks use either a legacy declaration or a saved inbound source.

  An authenticated external adapter supplies its verified source separately.
  Configure `:external_events` under this module as a map from {source, type}
  to a module implementing valid_payload?/1. No external types are enabled by
  default. Validators receive JSON objects (binary keys).
  """
  import Ecto.Query

  alias RintoPMO.EventBus.{
    AgentNotification,
    Conversation,
    Gitea,
    GiteaContext,
    InboundWebhooks,
    ProcessEvent,
    Receipt,
    Status
  }

  alias RintoPMO.References.{Reference, Web}
  alias RintoPMO.Repo

  @type admission :: {:ok, %{receipt_id: Ecto.UUID.t(), duplicate: boolean()}} | {:error, atom()}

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

  @spec submit_verified(String.t(), map()) :: admission()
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
      when type in ["document.created", "document.published"] do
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

  def submit_declared(
        %{"source" => source, "event_id" => id, "type" => type, "payload" => payload} = envelope
      )
      when map_size(envelope) == 4 do
    with true <- Conversation.identifier?(source),
         :ok <- validate_declared(source, type, payload),
         true <- is_binary(id) and String.trim(id) != "" do
      admit("external/" <> source, id, type, payload)
    else
      false -> {:error, :invalid_fields}
      {:error, _} = error -> error
    end
  end

  def submit_declared(_), do: {:error, :invalid_fields}

  defp validate_declared(_, "conversation.stage_completed", payload) do
    if Conversation.valid_payload?(payload), do: :ok, else: {:error, :invalid_fields}
  end

  defp validate_declared("multica", "agent.notification", payload) do
    result =
      if json?(payload), do: AgentNotification.validate(payload), else: {:error, :invalid_json}

    case result do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_fields, %{card: reason}}}
    end
  end

  defp validate_declared(_, "agent.notification", _), do: {:error, :invalid_fields}
  defp validate_declared(_, _, _), do: {:error, :unknown_event}

  @doc "Uses the address for routing and the incoming event header to identify the provider."
  @spec submit_inbound(String.t(), [{String.t(), String.t()}], map()) :: admission() | :ignored
  def submit_inbound(webhook_id, headers, body) do
    with {:ok, webhook} <- InboundWebhooks.fetch(webhook_id) do
      if List.keymember?(headers, "x-gitea-event", 0) do
        submit_gitea_event(webhook.id, headers, body)
      else
        {:error, :invalid_fields}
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

  defp insert_receipt(attrs, gitea) do
    case Repo.insert_all(Receipt, [attrs],
           on_conflict: :nothing,
           conflict_target: [:source, :event_id]
         ) do
      {1, _} -> enqueue(attrs.id)
      {0, _} -> replay(attrs, gitea)
    end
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

  defp replay(attrs, gitea) do
    original = Repo.get_by!(Receipt, source: attrs.source, event_id: attrs.event_id)

    if original.digest == replay_digest(original, attrs, gitea) do
      {:ok, %{receipt_id: original.id, duplicate: true}}
    else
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
