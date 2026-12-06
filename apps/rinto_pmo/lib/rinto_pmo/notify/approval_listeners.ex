defmodule RintoPMO.Notify.ApprovalListeners do
  @moduledoc "Owns this node's Feishu approval sidecars and reconciles them with bot state."
  use GenServer

  import Ecto.Query
  require Logger

  alias RintoPMO.EventBus.KnowledgeApproval
  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Binding, BindingListener, Bot}
  alias RintoPMO.{OSProcess, Repo}

  @pauses RintoPMO.Notify.ApprovalPauses
  @tasks RintoPMO.Notify.ApprovalTasks
  @prefix "notify-approval:"
  @min_backoff 500
  @max_backoff 30_000
  @scan_interval 30_000
  @max_line_bytes 65_536

  def enabled?, do: Application.get_env(:rinto_pmo, __MODULE__, true)

  def children do
    [
      {Registry, keys: :duplicate, name: @pauses},
      {Task.Supervisor, name: @tasks, max_children: 64},
      __MODULE__
    ]
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Stop before a bot transaction and prevent restarts until it commits or rolls back."
  def transact_paused(id, transaction), do: paused(id, fn -> Repo.transact(transaction) end)

  def paused(id, transition) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> pause_if_enabled(id, transition)
      :error -> {:error, :not_found}
    end
  end

  defp pause_if_enabled(id, transition) do
    cond do
      Process.whereis(@pauses) -> with_pause(id, transition)
      enabled?() -> {:error, :admission_unavailable}
      true -> transition.()
    end
  end

  defp with_pause(id, transition) do
    # The pause belongs to the caller, not the manager. It remains visible
    # across a manager restart and Registry releases it if the caller dies.
    {:ok, _} = Registry.register(@pauses, id, nil)

    try do
      with :ok <- stop_for_transition(id), do: transition.()
    after
      Registry.unregister(@pauses, id)
      reconcile(id)
    end
  end

  defp stop_for_transition(id) do
    GenServer.call(__MODULE__, {:pause, id}, :infinity)
  catch
    :exit, {reason, _} when reason in [:noproc, :shutdown] -> {:error, :admission_unavailable}
  end

  def reconcile(id) do
    with {:ok, id} <- Ecto.UUID.cast(id), do: GenServer.cast(__MODULE__, {:reconcile, id})
    :ok
  end

  @impl true
  def init(_opts) do
    state = %{entries: %{}}
    {:ok, state, {:continue, :scan}}
  end

  @impl true
  def handle_continue(:scan, state), do: scan(state)

  @impl true
  def handle_call({:pause, id}, _from, state) do
    case stop(id, state) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, state} -> {:reply, {:error, :admission_unavailable}, state}
    end
  end

  @impl true
  def handle_cast({:reconcile, id}, state), do: {:noreply, reconcile_bot(id, state)}

  @impl true
  def handle_info(:scan, state), do: scan(state)

  def handle_info({:retry, id, token}, state) do
    case state.entries[id] do
      %{timer: {_, ^token}} = entry ->
        {:noreply, reconcile_bot(id, put_entry(state, id, %{entry | timer: nil}))}

      _obsolete ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.entries, fn {_id, entry} -> entry.ref == ref end) do
      {id, entry} ->
        delay = if now() - entry.started >= @max_backoff, do: @min_backoff, else: entry.delay
        {:noreply, retry(state, id, delay)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:os_process, @prefix <> id, {:stdout, line}}, state) do
    with %{pid: pid} when is_pid(pid) <- state.entries[id],
         false <- paused?(id),
         {:ok, %{"id" => request_id} = callback} when byte_size(request_id) == 36 <-
           Jason.decode(line) do
      dispatch(self(), pid, id, request_id, callback)
    end

    {:noreply, state}
  end

  def handle_info({:toast, id, pid, request_id, toast}, state) do
    if match?(%{pid: ^pid}, state.entries[id]) do
      _ = OSProcess.send(pid, [Jason.encode!(%{id: request_id, toast: toast}), "\n"])
    end

    {:noreply, state}
  end

  # Stderr is deliberately discarded; unexpected process output never goes into logs.
  def handle_info(_message, state), do: {:noreply, state}

  defp dispatch(owner, pid, id, request_id, callback) do
    _ =
      Task.Supervisor.start_child(@tasks, fn ->
        toast = KnowledgeApproval.handle(id, callback)
        send(owner, {:toast, id, pid, request_id, toast})
      end)

    :ok
  end

  defp scan(state) do
    ids =
      Repo.all(from b in Bot, where: b.state == "ready" and is_nil(b.deleted_at), select: b.id)

    state = Enum.reduce(Enum.uniq(ids ++ Map.keys(state.entries)), state, &reconcile_bot/2)
    Process.send_after(self(), :scan, @scan_interval)
    {:noreply, state}
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Feishu approval listener scan could not read bot state; will retry")
      Process.send_after(self(), :scan, @min_backoff)
      {:noreply, state}
  end

  defp reconcile_bot(id, state) do
    with false <- paused?(id) or BindingListener.running?(id),
         {:ok, %{state: "ready", deleted_at: nil} = bot} <- Notify.bot(id),
         :ok <- Binding.ensure_idle(bot),
         {:ok, secret} <- Bot.credential(bot),
         {:ok, config_line} <-
           Jason.encode(%{app_id: bot.app_id, brand: bot.brand, secret: secret}) do
      ensure_started(id, state, config_line)
    else
      _ineligible -> elem(stop(id, state), 1)
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Feishu approval listener could not read bot state; will reconcile again")
      state
  end

  defp paused?(id), do: Registry.lookup(@pauses, id) != []

  defp ensure_started(id, state, config) do
    case state.entries[id] do
      %{pid: pid} when is_pid(pid) -> state
      %{timer: {_ref, _token}} -> state
      %{delay: delay} -> start(id, config, state, delay)
      nil -> start(id, config, state, @min_backoff)
    end
  end

  defp start(id, config, state, delay) do
    script = Notify.config(:approval_script, default_script())

    opts = [
      id: @prefix <> id,
      cmd: "node",
      args: [script],
      framing: :lines,
      stderr: :discard,
      max_line_bytes: @max_line_bytes
    ]

    case OSProcess.start(opts) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        if OSProcess.send(pid, [config, "\n"]) == :ok do
          put_entry(state, id, %{pid: pid, ref: ref, started: now(), delay: delay, timer: nil})
        else
          Process.demonitor(ref, [:flush])
          _ = OSProcess.stop(pid)
          retry(state, id, delay)
        end

      {:error, _reason} ->
        retry(state, id, delay)
    end
  end

  defp stop(id, state) do
    # Use the stable name even after a manager restart while an old owner is
    # being reaped. Do not allow a binding helper to start if stop timed out.
    case OSProcess.stop(@prefix <> id) do
      result when result in [:ok, {:error, :not_found}] ->
        {entry, entries} = Map.pop(state.entries, id)
        if entry && entry.ref, do: Process.demonitor(entry.ref, [:flush])
        if entry && entry.timer, do: Process.cancel_timer(elem(entry.timer, 0))
        discard_output(@prefix <> id)
        {:ok, %{state | entries: entries}}

      {:error, _reason} ->
        {:error, state}
    end
  end

  defp discard_output(id) do
    receive do
      {:os_process, ^id, _event} -> discard_output(id)
    after
      0 -> :ok
    end
  end

  defp retry(state, id, delay) do
    Logger.warning(
      "Feishu approval listener for bot #{id} ended or could not start; retry in #{delay} ms"
    )

    token = make_ref()
    timer = Process.send_after(self(), {:retry, id, token}, delay)

    entry = %{
      pid: nil,
      ref: nil,
      started: nil,
      delay: min(delay * 2, @max_backoff),
      timer: {timer, token}
    }

    put_entry(state, id, entry)
  end

  defp put_entry(state, id, entry), do: %{state | entries: Map.put(state.entries, id, entry)}
  defp now, do: System.monotonic_time(:millisecond)

  defp default_script, do: Application.app_dir(:rinto_pmo, "priv/notify/approval-listener.cjs")
end
