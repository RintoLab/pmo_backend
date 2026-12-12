defmodule RintoPMO.Properties do
  @moduledoc "The sole writer of the monotonic property and label catalogue."
  use RintoPMO, :context

  require Logger
  alias RintoPMO.Knowledge.Label
  alias RintoPMO.Properties.{Input, Property, Text}

  @type audit :: %{actor_id: String.t(), channel: String.t()}
  @type result :: {:ok, map()} | {:error, atom() | {:property_version_conflict, map()}}

  @spec list(map()) :: {:ok, [map()]} | {:error, atom()}
  def list(filters) do
    with {:ok, name, nil} <- Text.filters(filters["name"], nil),
         {:ok, id} <- filter_id(filters) do
      list_matching(id, name)
    end
  end

  defp list_matching(nil, nil), do: {:ok, definitions(Property)}

  defp list_matching(nil, name) do
    {:ok, definitions(where(Property, [p], p.name == ^name))}
  end

  defp list_matching(id, name) do
    # Only a missing ID is an error. Compare the normalized name against
    # the same snapshot as the version and options, even during a rename.
    with {:ok, key} <- get(id) do
      if is_nil(name) or key.name == name, do: {:ok, [key]}, else: {:ok, []}
    end
  end

  defp filter_id(%{"property_id" => id}) do
    case Input.uuid(id) do
      :error -> {:error, :validation_error}
      ok -> ok
    end
  end

  defp filter_id(_), do: {:ok, nil}

  @spec get(String.t()) :: result()
  def get(id) do
    case definitions(where(Property, [p], p.id == ^id)) do
      [] -> {:error, :not_found}
      [key] -> {:ok, key}
    end
  end

  # One statement, so lock_version and the options always describe the same snapshot.
  defp definitions(query) do
    Repo.all(
      from p in query,
        left_join: l in assoc(p, :options),
        order_by: [p.name, l.position, l.value, l.id],
        preload: [options: l]
    )
    |> Enum.map(&view(&1, &1.options))
  end

  defp view(key, options) do
    key
    |> Map.take([:id, :name, :value_type, :lock_version])
    |> Map.put(:options, Enum.map(options, &Map.take(&1, [:id, :property_id, :value, :position])))
  end

  @spec create_property(map(), audit()) :: result()
  def create_property(attrs, audit) do
    with {:ok, changes} <- Input.create(attrs) do
      write(audit, :create, fn -> persist(%Property{}, [], changes) end)
    end
  end

  @spec update_property(String.t(), map(), audit()) :: result()
  def update_property(id, attrs, audit) do
    with {:ok, changes} <- Input.update(attrs) do
      write(audit, :update, fn -> lock_and_reconcile(id, changes) end)
    end
  end

  defp lock_and_reconcile(id, changes) do
    case Repo.one(from p in Property, where: p.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      key -> reconcile(key, changes)
    end
  end

  defp write(audit, action, fun) do
    with {:ok, key} <- Repo.transact(fun) do
      Logger.info(%{
        event: :property_catalogue_updated,
        actor_id: audit.actor_id,
        channel: audit.channel,
        action: action,
        property_id: key.id,
        lock_version: key.lock_version
      })

      {:ok, key}
    end
  rescue
    error in Postgrex.Error ->
      case error.postgres[:constraint] do
        "labels_property_id_value_unique" -> {:error, :validation_error}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp reconcile(key, changes) do
    # Lock every child before a composite FK cascade, even on a name-only patch.
    old =
      Repo.all(
        from l in Label, where: l.property_id == ^key.id, order_by: l.id, lock: "FOR UPDATE"
      )

    if changes.expected_lock_version == key.lock_version do
      persist(key, old, changes)
    else
      {:error, {:property_version_conflict, view(key, Enum.sort_by(old, & &1.position))}}
    end
  end

  defp persist(key, old, changes) do
    with :ok <- check_ids(old, changes.options),
         :ok <- check_values(changes.options),
         {:ok, saved} <- save_key(key, changes.name) do
      # ON UPDATE CASCADE copies the name, but not the parent's updated_at.
      # A full option edit already stamps every existing row below.
      if is_nil(changes.options) and key.name != saved.name do
        Repo.update_all(from(l in Label, where: l.property_id == ^saved.id),
          set: [updated_at: saved.updated_at]
        )
      end

      save_options(saved, changes.options)
      get(saved.id)
    end
  end

  defp check_ids(_, nil), do: :ok

  defp check_ids(old, options) do
    ids = for %{id: id} when not is_nil(id) <- options, do: id
    submitted = MapSet.new(ids)
    current = MapSet.new(old, & &1.id)

    cond do
      length(ids) != MapSet.size(submitted) -> {:error, :validation_error}
      not MapSet.subset?(submitted, current) -> {:error, :property_option_mismatch}
      not MapSet.equal?(submitted, current) -> {:error, :incomplete_option_set}
      true -> :ok
    end
  end

  defp check_values(nil), do: :ok
  defp check_values([]), do: :ok

  defp check_values(options) do
    unique = MapSet.new(options, & &1.value)
    if MapSet.size(unique) == length(options), do: :ok, else: {:error, :validation_error}
  end

  defp save_key(key, name) do
    version = if key.id, do: key.lock_version + 1, else: 1

    key
    |> Ecto.Changeset.change(name: name || key.name, lock_version: version)
    |> Ecto.Changeset.unique_constraint(:name, name: :properties_name_key)
    |> Repo.insert_or_update(mode: :savepoint)
    |> case do
      {:ok, saved} -> {:ok, saved}
      {:error, _} -> {:error, :property_name_conflict}
    end
  end

  defp save_options(_, nil), do: :ok
  defp save_options(_, []), do: :ok

  defp save_options(key, options) do
    # Membership was checked under lock. Update only existing rows, never upsert
    # a caller-provided UUID. Deferred uniqueness allows swaps within one edit.
    {new, existing} =
      options |> Enum.with_index() |> Enum.split_with(fn {o, _} -> is_nil(o.id) end)

    update_existing(key, existing)

    # Bound the number of PostgreSQL parameters even for large initial imports.
    new |> Enum.chunk_every(1000) |> Enum.each(&insert_options(key, &1))
  end

  defp insert_options(key, batch) do
    Repo.insert_all(
      Label,
      Enum.map(batch, fn {o, position} ->
        %{
          id: UUIDv7.generate(),
          property_id: key.id,
          name: key.name,
          value: o.value,
          position: position,
          inserted_at: key.updated_at,
          updated_at: key.updated_at
        }
      end)
    )
  end

  defp update_existing(_, []), do: :ok

  defp update_existing(key, existing) do
    ids = Enum.map(existing, fn {o, _} -> Ecto.UUID.dump!(o.id) end)
    values = Enum.map(existing, fn {o, _} -> o.value end)
    positions = Enum.map(existing, &elem(&1, 1))

    Repo.query!(
      """
      UPDATE labels l SET value = edits.value, position = edits.position, updated_at = $5
      FROM unnest($1::uuid[], $2::text[], $3::integer[]) edits(id,value,position)
      WHERE l.id = edits.id AND l.property_id = $4
      """,
      [ids, values, positions, Ecto.UUID.dump!(key.id), key.updated_at]
    )
  end
end
