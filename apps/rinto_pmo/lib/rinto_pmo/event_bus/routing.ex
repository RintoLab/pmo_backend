defmodule RintoPMO.EventBus.Routing do
  @moduledoc "The predefined event catalog and named, independently editable routing rules."
  import Ecto.Query
  alias RintoPMO.EventBus.{Gitea, History, NotificationRule, Rule, Targets}
  alias RintoPMO.Repo

  @sources Map.merge(
             %{
               "document.created" => "pmo",
               "document.published" => "pmo",
               "conversation.stage_completed" => "external/multica"
             },
             Map.new(Gitea.event_types(), &{&1, "external/gitea"})
           )
  def events, do: Enum.map(@sources, fn {type, source} -> %{source: source, type: type} end)

  def rules do
    rows = Repo.all(from r in NotificationRule, order_by: r.id, preload: [:selections])
    latest = History.latest()
    Enum.map(rows, &Map.put(view(&1), :latest, latest[&1.id]))
  end

  def create(params), do: save(nil, params)

  def update(id, params) do
    with {:ok, id} <- cast_id(id), do: save(id, params)
  end

  defp save(
         id,
         %{"name" => name, "enabled" => enabled, "events" => events, "target_ids" => ids} = params
       )
       when map_size(params) == 4 and is_boolean(enabled) and is_list(events) and is_list(ids) do
    with {:ok, name} <- name(name),
         true <- events != [] and Enum.all?(events, &Map.has_key?(@sources, &1)),
         {:ok, ids} <- target_ids(ids) do
      Repo.transact(fn -> persist(id, name, enabled, Enum.uniq(events), ids) end)
    else
      _ -> {:error, :invalid_fields}
    end
  end

  defp save(_, _), do: {:error, :invalid_fields}

  defp persist(id, name, enabled, events, ids) do
    Targets.lock_selected_bots(ids)

    with {:ok, rule} <- locked(id), true <- Targets.selectable?(ids) do
      rule =
        rule |> Ecto.Changeset.change(name: name, enabled: enabled) |> Repo.insert_or_update!()

      Repo.delete_all(from r in Rule, where: r.rule_id == ^rule.id)

      rows =
        for event <- events,
            target <- ids,
            do: %{
              rule_id: rule.id,
              type: event,
              source: Map.fetch!(@sources, event),
              target_id: target,
              enabled: true
            }

      Repo.insert_all(Rule, rows)
      {:ok, view(Repo.preload(rule, :selections, force: true))}
    else
      false -> {:error, :invalid_fields}
      other -> other
    end
  end

  defp locked(nil), do: {:ok, %NotificationRule{}}

  defp locked(id) do
    case Repo.one(from r in NotificationRule, where: r.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      rule -> {:ok, rule}
    end
  end

  def toggle(id, %{"enabled" => enabled} = p) when is_boolean(enabled) and map_size(p) == 1 do
    with {:ok, uuid} <- cast_id(id),
         {1, _} <-
           Repo.update_all(from(r in NotificationRule, where: r.id == ^uuid),
             set: [enabled: enabled]
           ) do
      {:ok, %{id: uuid, enabled: enabled}}
    else
      _ -> {:error, :not_found}
    end
  end

  def toggle(_, _), do: {:error, :invalid_fields}

  def name(value) when is_binary(value) and byte_size(value) in 1..255 do
    if String.trim(value) != "" and not String.contains?(value, <<0>>),
      do: {:ok, String.trim(value)},
      else: {:error, :invalid_fields}
  end

  def name(_), do: {:error, :invalid_fields}
  def cast_id(id) when is_binary(id) and byte_size(id) == 36, do: case_cast(Ecto.UUID.cast(id))
  def cast_id(_), do: {:error, :not_found}
  defp case_cast(:error), do: {:error, :not_found}
  defp case_cast(ok), do: ok

  defp target_ids(ids) do
    cast = for id <- ids, {:ok, uuid} <- [cast_id(id)], do: uuid
    if ids != [] and length(cast) == length(ids), do: {:ok, Enum.uniq(cast)}, else: :error
  end

  defp view(rule),
    do: %{
      id: rule.id,
      name: rule.name,
      enabled: rule.enabled,
      events: values(rule, :type),
      target_ids: values(rule, :target_id)
    }

  defp values(rule, key),
    do: rule.selections |> Enum.map(&Map.fetch!(&1, key)) |> Enum.uniq() |> Enum.sort()
end
