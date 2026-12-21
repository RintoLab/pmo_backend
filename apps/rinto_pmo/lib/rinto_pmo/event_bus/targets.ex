defmodule RintoPMO.EventBus.Targets do
  @moduledoc "A webhook's logical ID survives edits; queued sends reference an immutable version."
  import Ecto.Query
  alias RintoPMO.EventBus.{Delivery, Routing, Rule, Target}
  alias RintoPMO.Notify
  alias RintoPMO.Notify.Bot
  alias RintoPMO.PublishWebhooks.{Destination, Transport}
  alias RintoPMO.Repo

  def list do
    refs =
      Repo.all(
        from r in Rule,
          where: not is_nil(r.rule_id),
          group_by: r.target_id,
          select: {r.target_id, count(r.rule_id, :distinct)}
      )
      |> Map.new()

    Repo.all(
      from [t, b] in visible(),
        order_by: t.id,
        select: {t, b}
    )
    |> Enum.map(fn {t, b} ->
      Map.put(view(t, b), :rule_count, Map.get(refs, t.logical_id || t.id, 0))
    end)
  end

  defp visible do
    from t in Target,
      left_join: b in Bot,
      on: b.id == t.bot_id,
      where:
        t.current and t.channel in ["feishu", "webhook", "persistent"] and is_nil(b.deleted_at)
  end

  # Called within a rule write. The FK points at the root, not its current version.
  def selectable?(ids) do
    locked =
      Repo.all(
        from t in Target,
          where: t.id in ^ids and is_nil(t.logical_id),
          order_by: t.id,
          lock: "FOR KEY SHARE",
          select: t.id
      )

    query =
      from t in available(),
        where: type(fragment("coalesce(?, ?)", t.logical_id, t.id), :binary_id) in ^ids

    length(locked) == length(ids) and Repo.aggregate(query, :count) == length(ids)
  end

  def lock_selected_bots(ids) do
    bot_ids =
      Repo.all(
        from t in Target,
          where: t.id in ^ids and t.channel == "feishu" and not is_nil(t.bot_id),
          select: t.bot_id
      )

    Notify.lock_active_bot_ids(bot_ids)
  end

  defp available do
    from t in Target,
      left_join: b in Bot,
      on: b.id == t.bot_id,
      where: t.current and t.enabled,
      where:
        t.channel == "persistent" or
          (t.channel == "webhook" and not is_nil(t.destination)) or
          (t.channel == "feishu" and is_nil(b.deleted_at) and b.secret_plaintext and
             b.state == "ready" and
             b.binding_version == t.binding_version)
  end

  @doc false
  def persistent_query({:id, id}), do: from(t in persistent_targets(), where: t.id == ^id)

  def persistent_query({:name, name}),
    do: from(t in persistent_targets(), where: fragment("? COLLATE \"C\" = ?", t.name, ^name))

  defp persistent_targets do
    from t in Target,
      where: t.channel == "persistent" and is_nil(t.logical_id) and t.current and t.enabled
  end

  def register(%{"channel" => "persistent", "name" => raw} = p) when map_size(p) == 2 do
    with {:ok, name} <- channel_name(raw) do
      changeset =
        %Target{channel: "persistent", name: name}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.unique_constraint(:name, name: :bus_targets_persistent_name_unique)

      case Repo.insert(changeset, log: false) do
        {:ok, target} -> {:ok, view(target, nil)}
        {:error, _changeset} -> {:error, :channel_name_taken}
      end
    end
  end

  def register(%{"channel" => "webhook", "name" => name, "destination_url" => url} = p)
      when map_size(p) == 3 do
    with {:ok, name} <- Routing.name(name), {:ok, dest, host} <- Destination.protect(url) do
      insert_webhook(name, dest, host, nil)
    end
  end

  def register(%{"channel" => "feishu", "bot_id" => id} = p) when map_size(p) == 2 do
    Repo.transact(fn ->
      with {:ok, bot} <- Notify.lock_bot(id),
           true <- bot.secret_plaintext and bot.state == "ready" do
        register_binding(bot)
      else
        false -> {:error, :bot_not_ready}
        error -> error
      end
    end)
  end

  def register(_), do: {:error, :invalid_fields}

  @doc false
  def channel_name(name) when is_binary(name) do
    if String.valid?(name), do: Routing.name(name), else: {:error, :invalid_fields}
  end

  def channel_name(_), do: {:error, :invalid_fields}

  defp insert_webhook(name, dest, host, logical_id) do
    target =
      Repo.insert!(%Target{
        name: name,
        channel: "webhook",
        destination: dest,
        host: host,
        logical_id: logical_id
      })

    {:ok, view(target, nil)}
  end

  defp register_binding(bot) do
    fields = [channel: "feishu", bot_id: bot.id, binding_version: bot.binding_version]
    t = Repo.get_by(Target, fields) || Repo.insert!(struct!(Target, fields))
    {:ok, view(t, bot)}
  end

  def update(id, %{"name" => name} = p) do
    with {:ok, id} <- Routing.cast_id(id),
         {:ok, name} <- Routing.name(name),
         true <- Map.keys(p) -- ~w(name destination_url) == [] do
      Repo.transact(fn -> update_locked(id, name, p) end)
    else
      false -> {:error, :invalid_fields}
      error -> error
    end
  end

  def update(_, _), do: {:error, :invalid_fields}

  defp update_locked(id, name, p) do
    # Serialize concurrent address edits on the stable logical identity.
    with {:ok, target} <- lock_current_webhook(id),
         do: replace_address(target, name, Map.fetch(p, "destination_url"))
  end

  defp replace_address(t, name, :error),
    do: {:ok, view(Repo.update!(Ecto.Changeset.change(t, name: name)), nil)}

  defp replace_address(t, name, {:ok, url}) do
    with {:ok, dest, host} <- Destination.protect(url) do
      Repo.update!(Ecto.Changeset.change(t, current: false))
      insert_webhook(name, dest, host, t.logical_id || t.id)
    end
  end

  @spec delete(String.t()) ::
          {:ok, :deleted} | {:error, :not_found | {:notification_in_use, map()}}
  def delete(id) do
    with {:ok, id} <- Routing.cast_id(id), do: Repo.transact(fn -> delete_locked(id) end)
  end

  defp delete_locked(id) do
    with %Target{} <- lock_root(id),
         true <- Repo.exists?(from t in visible(), where: t.id == ^id or t.logical_id == ^id) do
      delete_versions(id)
    else
      _ -> {:error, :not_found}
    end
  end

  defp delete_versions(id) do
    children = from t in Target, where: t.logical_id == ^id

    # Deliveries refer directly to physical versions, so pin all those FK
    # parents, not just the root, before counting references.
    versions = Repo.all(from t in children, order_by: t.id, lock: "FOR UPDATE", select: t.id)
    ids = [id | versions]

    blockers = %{
      rule_selections: Repo.aggregate(from(r in Rule, where: r.target_id in ^ids), :count),
      deliveries: Repo.aggregate(from(d in Delivery, where: d.target_id in ^ids), :count),
      tests:
        Repo.aggregate(
          from(t in Target, where: t.id in ^ids and not is_nil(t.last_test)),
          :count
        )
    }

    if Enum.all?(Map.values(blockers), &(&1 == 0)) do
      Repo.delete_all(children)
      {1, _} = Repo.delete_all(from t in Target, where: t.id == ^id)
      {:ok, :deleted}
    else
      {:error, {:notification_in_use, %{blockers: blockers}}}
    end
  end

  defp lock_root(id) do
    Repo.one(from t in Target, where: t.id == ^id and is_nil(t.logical_id), lock: "FOR UPDATE")
  end

  def test(id) do
    with {:ok, id} <- Routing.cast_id(id), do: Repo.transact(fn -> test_locked(id) end)
  end

  defp test_locked(id) do
    # Keep deletion out while the bounded probe is sending and recording
    # its result, including when the current address is not the root.
    with {:ok, t} <- lock_current_webhook(id) do
      key = Ecto.UUID.generate()
      result = Transport.post_json(t.destination, key, Jason.encode!(%{test: true, test_id: key}))
      evidence = Map.put(test_result(result), "at", DateTime.to_iso8601(DateTime.utc_now()))
      Repo.update!(Ecto.Changeset.change(t, last_test: evidence))
      {:ok, evidence}
    end
  end

  defp lock_current_webhook(id) do
    with %Target{} <- lock_root(id), %Target{} = target <- Repo.one(current_webhook(id)) do
      {:ok, target}
    else
      nil -> {:error, :not_found}
    end
  end

  defp test_result({:ok, %{status: code}}),
    do: %{"succeeded" => code in 200..299, "http_status" => code}

  defp test_result({:error, _}), do: %{"succeeded" => false, "reason" => "transport_failed"}

  defp current_webhook(id),
    do:
      from(t in Target,
        where:
          (t.logical_id == ^id or (is_nil(t.logical_id) and t.id == ^id)) and t.current and
            t.enabled and
            t.channel == "webhook"
      )

  defp ready?(%Target{channel: "persistent"}, _), do: true
  defp ready?(%Target{channel: "webhook", destination: dest}, _), do: is_binary(dest)

  defp ready?(%Target{channel: "feishu", binding_version: version}, %Bot{} = bot),
    do: bot.secret_plaintext and bot.state == "ready" and bot.binding_version == version

  defp ready?(_, _), do: false

  defp view(t, bot) do
    t
    |> Map.take([:channel, :enabled, :host, :bot_id, :binding_version, :last_test])
    |> Map.merge(%{
      id: t.logical_id || t.id,
      version_id: t.id,
      ready: t.enabled and ready?(t, bot),
      name: if(bot, do: bot.name, else: t.name)
    })
  end
end
