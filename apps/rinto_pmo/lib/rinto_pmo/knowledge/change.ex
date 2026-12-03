defmodule RintoPMO.Knowledge.Change do
  @moduledoc false

  use RintoPMO, :context

  alias RintoPMO.Actors.Actor
  alias RintoPMO.EventBus

  @doc "Validates the authenticated creation identity within the write transaction."
  def creator(%{channel: "mcp", actor_id: id}) when is_binary(id) do
    if Repo.one(
         from a in Actor,
           where: a.id == ^id and a.source == :multica and a.enabled and is_nil(a.archived_at),
           select: a.id,
           lock: "FOR SHARE"
       ) do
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
          channel: audit.channel
        }
      ])

    suffix = if action == "created", do: "created", else: "updated"
    payload = %{"resource_id" => id, "change" => action}
    payload = if confirmation, do: Map.put(payload, "confirmation", confirmation), else: payload
    EventBus.record_knowledge(event_id, "#{type}.#{suffix}", payload)
  end

  defp dump_operator(nil), do: nil
  defp dump_operator(id), do: Ecto.UUID.dump!(id)
end
