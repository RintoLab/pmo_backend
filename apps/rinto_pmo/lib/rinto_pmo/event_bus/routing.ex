defmodule RintoPMO.EventBus.Routing do
  @moduledoc "The predefined event catalog and named, independently editable routing rules."
  import Ecto.Query

  alias RintoPMO.EventBus.{
    Delivery,
    Gitea,
    History,
    InboundWebhook,
    InboundWebhooks,
    NotificationRule,
    Rule,
    Targets
  }

  alias RintoPMO.{EventBus, Repo}

  @requirement_types EventBus.requirement_types()
  @sources Map.merge(
             %{
               "document.created" => "pmo",
               "document.published" => "pmo",
               "agent.notification" => "external/multica"
             },
             Map.new(
               Enum.map(Gitea.event_types(), &{&1, "external/gitea"}) ++
                 Enum.map(
                   EventBus.knowledge_types() ++
                     EventBus.resource_exploration_types() ++ @requirement_types,
                   &{&1, "pmo"}
                 )
             )
           )
  # Existing PMO subscriptions predate the revision workflow or Skill removal. They still
  # route accepted work, but are not options for a new or replacement rule.
  @stored_sources Map.merge(
                    %{
                      "fact.created" => "pmo",
                      "habit.created" => "pmo",
                      "skill.created" => "pmo",
                      "skill.updated" => "pmo",
                      "skill.source_review_needed" => "pmo"
                    },
                    @sources
                  )
  def source(type), do: Map.get(@sources, type)
  def events, do: Enum.map(@sources, fn {type, source} -> %{source: source, type: type} end)

  def rules do
    rows =
      Repo.all(
        from r in NotificationRule,
          left_join: s in assoc(r, :selections),
          order_by: r.id,
          preload: [selections: s]
      )

    if Enum.all?(rows, &representable?(&1.selections)) do
      latest = History.latest()
      Enum.map(rows, &Map.put(view(&1), :latest, latest[&1.id]))
    else
      {:error, :invalid_fields}
    end
  end

  def create(params), do: save(nil, params)

  def update(id, params) do
    with {:ok, id} <- cast_id(id), do: save(id, params)
  end

  @spec delete(String.t()) ::
          {:ok, :deleted} | {:error, :not_found | {:notification_in_use, map()}}
  def delete(id) do
    with {:ok, id} <- cast_id(id), do: Repo.transact(fn -> delete_locked(id) end)
  end

  defp delete_locked(id) do
    with {:ok, rule} <- locked(id) do
      # Selections belong to the rule; deliveries (and their jobs/attempts) do not.
      case Repo.aggregate(from(d in Delivery, where: d.rule_id == ^id), :count) do
        0 ->
          Repo.delete_all(from r in Rule, where: r.rule_id == ^id)
          Repo.delete!(rule)
          {:ok, :deleted}

        count ->
          {:error, {:notification_in_use, %{blockers: %{deliveries: count}}}}
      end
    end
  end

  defp save(
         id,
         %{"name" => name, "enabled" => enabled, "target_ids" => ids} = params
       )
       when map_size(params) == 4 and is_boolean(enabled) and is_list(ids) do
    with {:ok, name} <- name(name),
         {:ok, mode, inputs} <- parse_inputs(params),
         {:ok, ids} <- target_ids(ids) do
      Repo.transact(fn -> persist(id, name, enabled, mode, inputs, ids) end)
    else
      _ -> {:error, :invalid_fields}
    end
  end

  defp save(_, _), do: {:error, :invalid_fields}

  defp parse_inputs(%{"events" => events}) when is_list(events) do
    parse_inputs(:legacy, Enum.map(events, &%{"source_id" => nil, "type" => &1}))
  end

  defp parse_inputs(%{"inputs" => inputs}) when is_list(inputs),
    do: parse_inputs(:explicit, inputs)

  defp parse_inputs(_), do: :error

  defp parse_inputs(mode, raw) do
    inputs = for item <- raw, {:ok, input} <- [parse_input(item)], do: input

    if raw != [] and length(inputs) == length(raw),
      do: {:ok, mode, Enum.uniq(inputs)},
      else: :error
  end

  defp parse_input(%{"source_id" => id, "type" => type} = input) when map_size(input) == 2 do
    with true <- valid_selector?(source(type), id),
         {:ok, source_id} <- if(is_nil(id), do: {:ok, nil}, else: cast_id(id)) do
      {:ok, {source_id, type}}
    end
  end

  defp parse_input(_), do: :error

  defp persist(id, name, enabled, mode, inputs, ids) do
    Targets.lock_selected_bots(ids)

    with {:ok, rule} <- locked(id),
         true <- compatible_update?(mode, rule) and valid_sources?(inputs),
         true <- Targets.selectable?(ids) and valid_channels?(inputs, ids) do
      rule =
        rule |> Ecto.Changeset.change(name: name, enabled: enabled) |> Repo.insert_or_update!()

      Repo.delete_all(from r in Rule, where: r.rule_id == ^rule.id)

      rows =
        for {source_id, event} <- inputs,
            target <- ids,
            do: %{
              rule_id: rule.id,
              inbound_webhook_id: source_id,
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

  defp valid_selector?("pmo", nil), do: true

  defp valid_selector?(source, id) when source in ["external/gitea", "external/multica"],
    do: not is_nil(id)

  defp valid_selector?(_, _), do: false

  defp compatible_update?(_, %{id: nil}), do: true

  defp compatible_update?(mode, %{id: id}) do
    rows = selections(id)

    representable?(rows) and
      (mode == :explicit or Enum.all?(rows, &(&1.source == "pmo" and not retired?(&1))))
  end

  defp selections(id) do
    Repo.all(from r in Rule, where: r.rule_id == ^id, order_by: r.id)
  end

  # Flatten only a lossless rectangle. Duplicate pairs must not hide holes.
  defp representable?([]), do: false

  defp representable?(rows) do
    targets = MapSet.new(rows, & &1.target_id)

    rows
    |> Enum.group_by(&{&1.inbound_webhook_id, &1.type})
    |> Enum.all?(fn {_, group} ->
      MapSet.new(group, & &1.target_id) == targets and
        Enum.all?(group, &valid_row?/1) and
        length(Enum.uniq_by(group, &{&1.source, &1.enabled})) == 1
    end)
  end

  defp valid_row?(%{type: "conversation.stage_completed"}), do: true

  defp valid_row?(row) do
    @stored_sources[row.type] == row.source and
      (retired?(row) or (row.enabled and valid_selector?(row.source, row.inbound_webhook_id)))
  end

  defp retired?(row), do: retired?(row.source, row.type, row.inbound_webhook_id)

  defp retired?(_, "conversation.stage_completed", _), do: true

  defp retired?(source, _, id),
    do: is_nil(id) and source in ["external/gitea", "external/multica"]

  defp valid_sources?(inputs) do
    concrete = for {id, _} = input <- inputs, not is_nil(id), do: input
    ids = concrete |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    sources =
      if ids == [] do
        MapSet.new()
      else
        Repo.all(
          from w in InboundWebhook,
            where: w.id in ^ids,
            order_by: w.id,
            lock: "FOR KEY SHARE",
            select: w.id
        )
        |> MapSet.new()
      end

    Enum.all?(concrete, fn {id, type} ->
      MapSet.member?(sources, id) and type in InboundWebhooks.supported_events()
    end)
  end

  defp valid_channels?(inputs, ids) do
    not Enum.any?(inputs, fn {_, type} -> type in @requirement_types end) or
      not Repo.exists?(
        from t in RintoPMO.EventBus.Target,
          where: t.id in ^ids and t.channel not in ["webhook", "persistent"]
      )
  end

  defp locked(nil), do: {:ok, %NotificationRule{}}

  defp locked(id) do
    case Repo.one(from r in NotificationRule, where: r.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      rule -> {:ok, rule}
    end
  end

  def toggle(id, %{"enabled" => enabled} = p) when is_boolean(enabled) and map_size(p) == 1 do
    with {:ok, uuid} <- cast_id(id) do
      Repo.transact(fn -> set_enabled(uuid, enabled) end)
    end
  end

  def toggle(_, _), do: {:error, :invalid_fields}

  defp set_enabled(id, false) do
    with {:ok, rule} <- locked(id), do: switch(rule, false)
  end

  defp set_enabled(id, true) do
    # Bot retirement locks bots before rules. Recheck the entire selection
    # after acquiring the parent lock, not just the subset we pre-locked.
    before = selections(id)
    ids = before |> Enum.map(& &1.target_id) |> Enum.uniq()
    Targets.lock_selected_bots(ids)

    with {:ok, rule} <- locked(id),
         true <- before == selections(id) and representable?(before),
         inputs = for(row <- before, not retired?(row), do: {row.inbound_webhook_id, row.type}),
         true <- inputs != [] and valid_sources?(inputs),
         true <- Targets.selectable?(ids) and valid_channels?(inputs, ids) do
      switch(rule, true)
    else
      false -> {:error, :invalid_fields}
      error -> error
    end
  end

  defp switch(rule, enabled) do
    Repo.update!(Ecto.Changeset.change(rule, enabled: enabled))
    {:ok, %{id: rule.id, enabled: enabled}}
  end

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

  defp view(rule) do
    inputs =
      rule.selections
      |> Enum.map(&%{source_id: &1.inbound_webhook_id, source: &1.source, type: &1.type})
      |> Enum.uniq()
      |> Enum.sort_by(&{&1.source_id, &1.type})

    %{
      id: rule.id,
      name: rule.name,
      enabled: rule.enabled,
      inputs: inputs,
      retired_inputs:
        for(
          row <- inputs,
          retired?(row.source, row.type, row.source_id),
          do: Map.take(row, [:source_id, :type])
        ),
      events:
        for(%{source: "pmo", type: type} <- inputs, @stored_sources[type] == "pmo", do: type),
      target_ids: rule.selections |> Enum.map(& &1.target_id) |> Enum.uniq() |> Enum.sort()
    }
  end
end
