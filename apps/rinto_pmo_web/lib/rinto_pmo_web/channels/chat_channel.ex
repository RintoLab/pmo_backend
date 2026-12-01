defmodule RintoPMOWeb.ChatChannel do
  @moduledoc "Subscription to one Multica chat, with an authoritative snapshot after reconnect."
  use Phoenix.Channel

  alias RintoPMO.MulticaChat.{Client, Realtime}
  alias RintoPMOWeb.ErrorJSON

  @impl true
  def join("chat:" <> id, _params, socket) do
    case Client.get_session(id) do
      {:ok, %{"id" => session}} ->
        :ok = Realtime.subscribe(session)
        send(self(), :sync)

        {:ok, %{realtime: status(Realtime.ready?())},
         assign(socket, session: session, tasks: MapSet.new(), deleted: false)}

      {:error, reason} ->
        {:error, error(reason)}
    end
  end

  @impl true
  def handle_in("sync", _params, socket) do
    send(self(), :sync)
    {:reply, :ok, socket}
  end

  @impl true
  def handle_info(_message, %{assigns: %{deleted: true}} = socket), do: {:noreply, socket}

  def handle_info(:sync, socket), do: {:noreply, sync(socket)}

  def handle_info({:multica_chat_connection, :ready}, socket) do
    push(socket, "realtime", %{status: "ready"})
    {:noreply, socket |> unwatch_all() |> sync()}
  end

  def handle_info({:multica_chat_connection, :disconnected}, socket) do
    push(socket, "realtime", %{status: "disconnected"})
    {:noreply, socket}
  end

  def handle_info({:multica_chat, :message, %{"task_id" => task} = message}, socket) do
    push(socket, "message", message)
    {new?, socket} = watch(socket, task)
    if new?, do: recover_text(socket, task)
    {:noreply, socket}
  end

  def handle_info({:multica_chat, :text, %{task_id: task} = fragment}, socket) do
    if known?(socket, task), do: push(socket, "text", fragment)
    {:noreply, socket}
  end

  def handle_info({:multica_chat, :done, %{task_id: task} = result}, socket) do
    push(socket, "finished", result)
    {:noreply, socket |> unwatch(task) |> sync()}
  end

  def handle_info({:multica_chat, :terminal, %{task_id: task}}, socket) do
    if known?(socket, task),
      do: {:noreply, socket |> unwatch(task) |> sync()},
      else: {:noreply, socket}
  end

  def handle_info({:multica_chat, :deleted, _}, socket), do: {:noreply, delete(socket)}

  defp sync(socket) do
    session = socket.assigns.session

    case Client.pending_task(session) do
      {:ok, pending} ->
        {_, socket} = watch(socket, pending && pending["task_id"])
        send_snapshot(socket, pending, recover_pending(pending))

      {:error, reason} ->
        sync_failed(socket, reason)
    end
  end

  defp send_snapshot(socket, candidate, recovery) do
    case Client.messages(socket.assigns.session) do
      {:ok, page} -> finish_snapshot(socket, page, candidate, recovery)
      {:error, reason} -> sync_failed(socket, reason)
    end
  end

  defp finish_snapshot(socket, page, candidate, recovery) do
    pending = remove_finished(candidate, page["messages"])
    push(socket, "snapshot", %{history: page, pending: format_pending(pending, recovery)})

    with %{} <- pending, {:error, reason} <- recovery do
      push(socket, "sync_error", error(reason))
    end

    Enum.reduce(page["messages"], socket, fn
      %{"role" => "assistant", "task_id" => task}, acc -> unwatch(acc, task)
      _message, acc -> acc
    end)
  end

  defp sync_failed(socket, :session_not_found), do: delete(socket)

  defp sync_failed(socket, reason) do
    push(socket, "sync_error", error(reason))
    socket
  end

  defp recover_pending(nil), do: {:ok, []}
  defp recover_pending(%{"task_id" => task}), do: Client.transcript(task, nil)

  defp remove_finished(nil, _messages), do: nil

  defp remove_finished(%{"task_id" => task} = pending, messages) do
    if Enum.any?(messages, &match?(%{"role" => "assistant", "task_id" => ^task}, &1)),
      do: nil,
      else: pending
  end

  defp format_pending(nil, _result), do: nil
  defp format_pending(pending, {:ok, rows}), do: Map.put(pending, "text", rows)
  defp format_pending(pending, {:error, _reason}), do: Map.put(pending, "text", nil)

  defp recover_text(socket, task) do
    case Client.transcript(task, nil) do
      {:ok, rows} ->
        Enum.each(rows, &push(socket, "text", Map.put(&1, "task_id", task)))

      {:error, reason} ->
        push(socket, "sync_error", error(reason))
    end
  end

  defp known?(socket, task), do: MapSet.member?(socket.assigns.tasks, task)

  defp watch(socket, task) when is_binary(task) and task != "" do
    if known?(socket, task) do
      {false, socket}
    else
      :ok = Realtime.subscribe_task(task)
      {true, assign(socket, :tasks, MapSet.put(socket.assigns.tasks, task))}
    end
  end

  defp watch(socket, _task), do: {false, socket}

  defp unwatch(socket, task) do
    if known?(socket, task), do: Realtime.unsubscribe_task(task)
    assign(socket, :tasks, MapSet.delete(socket.assigns.tasks, task))
  end

  defp unwatch_all(socket), do: Enum.reduce(socket.assigns.tasks, socket, &unwatch(&2, &1))

  defp delete(socket) do
    push(socket, "deleted", error(:session_not_found))
    socket |> unwatch_all() |> assign(:deleted, true)
  end

  defp error(reason), do: %{error: ErrorJSON.chat_code(reason)}
  defp status(true), do: "ready"
  defp status(false), do: "disconnected"
end
