defmodule RintoPMO.MulticaChat.AgentSync do
  @moduledoc """
  Refreshes the workspace's actor directory from the existing chat client.

  A successful list is applied atomically. Missing agents are archived, not
  deleted: chat sessions and document attribution can still refer to their IDs.
  A failed fetch or invalid snapshot leaves the previous directory untouched.
  """

  use GenServer
  import Ecto.Query
  require Logger

  alias RintoPMO.Actors.Actor
  alias RintoPMO.MulticaChat.Client
  alias RintoPMO.Repo

  @interval :timer.minutes(5)

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @impl true
  def init(opts) do
    send(self(), :refresh)
    {:ok, Keyword.get(opts, :interval, @interval)}
  end

  @impl true
  def handle_info(:refresh, interval) do
    case refresh() do
      :ok -> :ok
      {:error, :not_configured} -> :ok
      {:error, reason} -> Logger.warning("Multica actor directory refresh failed: #{reason}")
    end

    Process.send_after(self(), :refresh, interval)
    {:noreply, interval}
  end

  @doc "Fetches and persists one snapshot."
  @spec refresh() ::
          :ok | {:error, Client.reason() | :actor_id_collision | :database_unavailable}
  def refresh do
    now = DateTime.utc_now()

    with {:ok, agents} <- Client.agents(),
         {:ok, rows} <- snapshot_rows(agents, now) do
      persist(rows, now)
    end
  rescue
    # Do not log Ecto query parameters or HTTP response bodies.
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, :database_unavailable}
  end

  defp snapshot_rows(agents, now) do
    Enum.reduce_while(agents, {:ok, %{}}, fn agent, {:ok, rows} ->
      with {:ok, row} <- snapshot_row(agent, now),
           false <- Map.has_key?(rows, row.id) do
        {:cont, {:ok, Map.put(rows, row.id, row)}}
      else
        _invalid -> {:halt, {:error, :unexpected_response}}
      end
    end)
  end

  defp snapshot_row(%{"id" => id, "name" => name} = agent, now) do
    description = agent["description"]
    avatar_url = agent["avatar_url"]

    with {:ok, id} <- cast_id(id),
         true <- valid_text?(name) and String.trim(name) != "" and String.length(name) <= 255,
         true <- is_nil(description) or valid_text?(description),
         true <- is_nil(avatar_url) or valid_text?(avatar_url),
         {:ok, archived_at} <- archive_date(agent["archived_at"]) do
      {:ok,
       %{
         id: id,
         kind: :agent,
         source: :multica,
         name: name,
         description: description,
         avatar_url: avatar_url,
         enabled: is_nil(archived_at),
         archived_at: archived_at,
         inserted_at: now,
         updated_at: now
       }}
    end
  end

  defp cast_id(id) when byte_size(id) == 36, do: Ecto.UUID.cast(id)
  defp cast_id(_invalid), do: :error

  defp valid_text?(value), do: is_binary(value) and not String.contains?(value, <<0>>)

  defp archive_date(nil), do: {:ok, nil}

  defp archive_date(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, %{microsecond: {us, _precision}} = date, _offset} ->
        {:ok, %{date | microsecond: {us, 6}}}

      {:error, _reason} ->
        :error
    end
  end

  defp archive_date(_invalid), do: :error

  defp persist(rows, now) do
    case Repo.transact(fn -> apply_snapshot(rows, now) end) do
      {:ok, :synced} -> :ok
      error -> error
    end
  end

  defp apply_snapshot(rows, now) do
    {count, _} =
      Repo.insert_all(Actor, Map.values(rows),
        conflict_target: :id,
        on_conflict: replace_multica_metadata()
      )

    if count == map_size(rows) do
      archive_missing(Map.keys(rows), now)
      {:ok, :synced}
    else
      {:error, :actor_id_collision}
    end
  end

  defp replace_multica_metadata do
    from actor in Actor,
      where: actor.source == :multica,
      update: [
        set: [
          name: fragment("EXCLUDED.name"),
          description: fragment("EXCLUDED.description"),
          avatar_url: fragment("EXCLUDED.avatar_url"),
          enabled: fragment("EXCLUDED.enabled"),
          archived_at: fragment("EXCLUDED.archived_at"),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
  end

  defp archive_missing(ids, now) do
    Actor
    |> where([actor], actor.source == :multica and actor.enabled and actor.id not in ^ids)
    |> Repo.update_all(set: [enabled: false, archived_at: now, updated_at: now])
  end
end
