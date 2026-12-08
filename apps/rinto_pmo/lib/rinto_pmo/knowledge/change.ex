defmodule RintoPMO.Knowledge.Change do
  @moduledoc false

  use RintoPMO, :context

  alias RintoPMO.{Actors, EventBus}

  @doc "Validates the authenticated creation identity within the write transaction."
  def creator(%{channel: "mcp", actor_id: id}) when is_binary(id) do
    if Actors.lock_active_multica_agent?(id) do
      {:ok, id}
    else
      {:error, :knowledge_agent_required}
    end
  end

  def creator(_audit), do: {:error, :knowledge_agent_required}

  @doc "Appends a change and a routable receipt for the same committed operation."
  def record(type, id, action, version, audit, confirmation \\ nil)
      when type in [:fact, :habit, :skill] do
    true = Repo.in_transaction?()
    event_id = Ecto.UUID.generate()

    {1, _} =
      Repo.insert_all("knowledge_changes", [
        %{
          id: Ecto.UUID.dump!(event_id),
          resource_type: Atom.to_string(type),
          resource_id: Ecto.UUID.dump!(id),
          action: action,
          version: version,
          performed_at: DateTime.utc_now(),
          operator_id: dump_operator(audit[:actor_id]),
          channel: audit.channel,
          channel_subject: audit[:channel_subject]
        }
      ])

    suffix = event_suffix(type, action)
    payload = %{"resource_id" => id, "change" => action}
    payload = if type in [:fact, :habit], do: Map.merge(version, payload), else: payload
    payload = if confirmation, do: Map.put(payload, "confirmation", confirmation), else: payload
    EventBus.record_knowledge(event_id, "#{type}.#{suffix}", payload)
  end

  defp event_suffix(type, action)
       when type in [:fact, :habit] and action in ["created", "corrected", "edited"],
       do: "revision_proposed"

  defp event_suffix(type, action)
       when type in [:fact, :habit] and action in ["confirmed", "rejected"],
       do: "revision_decided"

  defp event_suffix(:skill, "created"), do: "created"
  defp event_suffix(_type, "exploration_requested"), do: "exploration_requested"
  defp event_suffix(_type, _action), do: "updated"

  def list(type, resource_id) do
    wire_id = Ecto.UUID.dump!(resource_id)

    Repo.all(
      from c in "knowledge_changes",
        where: c.resource_type == ^Atom.to_string(type) and c.resource_id == ^wire_id,
        order_by: [desc: c.performed_at, desc: c.id],
        select: %{
          action: c.action,
          version: c.version,
          performed_at: type(c.performed_at, :utc_datetime_usec),
          operator_id: type(c.operator_id, Ecto.UUID),
          channel: c.channel,
          channel_subject: c.channel_subject
        }
    )
  end

  # Batch callers return the first failure to their enclosing transaction.
  def map_all(rows, fun), do: map_all(rows, fun, [])

  defp map_all([], _fun, result), do: {:ok, Enum.reverse(result)}

  defp map_all([row | rest], fun, result) do
    case fun.(row) do
      {:ok, value} -> map_all(rest, fun, [value | result])
      error -> error
    end
  end

  defp dump_operator(nil), do: nil
  defp dump_operator(id), do: Ecto.UUID.dump!(id)
end
