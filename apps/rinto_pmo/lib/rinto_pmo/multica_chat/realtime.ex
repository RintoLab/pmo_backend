defmodule RintoPMO.MulticaChat.Realtime do
  @moduledoc "Owns one authenticated, server-side Multica WebSocket for the configured workspace."
  use GenServer

  alias Mint.HTTP
  alias Mint.WebSocket
  alias Phoenix.PubSub
  alias RintoPMO.MulticaChat.{Client, Events}

  @pubsub RintoPMO.PubSub
  @status_topic "multica_chat:connection"
  @auth_timeout 8_000
  @idle_timeout 75_000
  @first_retry 1_000
  @last_retry 30_000

  defstruct [
    :conn,
    :ref,
    :websocket,
    :timer,
    ready: false,
    retry: @first_retry,
    tls: []
  ]

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.take(opts, [:cacerts]), name: name)
  end

  def subscribe(session_id) do
    :ok = PubSub.subscribe(@pubsub, @status_topic)
    PubSub.subscribe(@pubsub, session_topic(session_id))
  end

  def subscribe_task(task_id), do: PubSub.subscribe(@pubsub, task_topic(task_id))
  def unsubscribe_task(task_id), do: PubSub.unsubscribe(@pubsub, task_topic(task_id))
  def ready?, do: GenServer.call(__MODULE__, :ready?)

  @doc false
  def publish({:session, id, type, payload}) do
    PubSub.broadcast(@pubsub, session_topic(id), {:multica_chat, type, payload})
  end

  def publish({:task, id, type, payload}) do
    PubSub.broadcast(@pubsub, task_topic(id), {:multica_chat, type, payload})
  end

  def publish(:ignore), do: :ok

  defp session_topic(id), do: "multica_chat:session:#{id}"
  defp task_topic(id), do: "multica_chat:task:#{id}"

  @impl true
  def init(tls_opts), do: {:ok, %__MODULE__{tls: tls_opts}, {:continue, :connect}}

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_call(:ready?, _from, state), do: {:reply, state.ready, state}

  @impl true
  def handle_info(:connect, state), do: {:noreply, connect(state)}

  def handle_info({:deadline, tag}, %{timer: {_timer_ref, tag}} = state),
    do: {:noreply, disconnect(state)}

  def handle_info(message, %{conn: conn} = state) when not is_nil(conn) do
    case WebSocket.stream(conn, message) do
      {:ok, conn, responses} -> {:noreply, consume(responses, %{state | conn: conn})}
      {:error, conn, _reason, _responses} -> {:noreply, disconnect(%{state | conn: conn})}
      :unknown -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp connect(state) do
    case Client.credentials() do
      {:ok, origin, _token, workspace_id} -> open(state, origin, workspace_id)
      {:error, :not_configured} -> state
    end
  end

  defp open(state, origin, workspace_id) do
    path = "/ws?" <> URI.encode_query(workspace_id: workspace_id)

    case HTTP.connect(:https, origin.host, origin.port || 443,
           protocols: [:http1],
           transport_opts: [timeout: 3_000] ++ state.tls
         ) do
      {:ok, conn} ->
        case WebSocket.upgrade(:wss, conn, path, []) do
          {:ok, conn, ref} -> arm(%{state | conn: conn, ref: ref}, @auth_timeout)
          {:error, conn, _reason} -> disconnect(%{state | conn: conn})
        end

      {:error, _reason} ->
        disconnect(state)
    end
  end

  defp consume([], state), do: state

  defp consume([response | rest], state) do
    case consume_response(response, state) do
      {:ok, next} -> consume(rest, next)
      {:error, next} -> disconnect(next)
    end
  end

  defp consume_response({:status, ref, 101}, %{ref: ref} = state), do: {:ok, state}
  defp consume_response({:status, ref, _status}, %{ref: ref} = state), do: {:error, state}

  # On HTTP/1 a 101 response is complete as soon as its headers have arrived.
  defp consume_response({:headers, ref, headers}, %{ref: ref, websocket: nil} = state),
    do: complete_upgrade(state, ref, headers)

  defp consume_response({:data, ref, bytes}, %{ref: ref, websocket: websocket} = state)
       when not is_nil(websocket) do
    case WebSocket.decode(websocket, bytes) do
      {:ok, websocket, frames} ->
        state = %{state | websocket: websocket}
        state = if state.ready and frames != [], do: arm(state, @idle_timeout), else: state
        Enum.reduce_while(frames, {:ok, state}, &consume_frame/2)

      {:error, _websocket, _reason} ->
        {:error, state}
    end
  end

  defp consume_response({:error, ref, _reason}, %{ref: ref} = state), do: {:error, state}
  defp consume_response(_response, state), do: {:ok, state}

  # Mint.WebSocket 1.0.6's inferred success typing only reports errors here.
  # Its documented success return is covered by the localhost WSS handshake test.
  @dialyzer {:no_match, complete_upgrade: 3}
  defp complete_upgrade(state, ref, headers) do
    case WebSocket.new(state.conn, ref, 101, headers) do
      {:ok, conn, websocket} ->
        state = %{state | conn: conn, websocket: websocket}

        case Client.credentials() do
          {:ok, _origin, token, _workspace} ->
            send_frame(state, {:text, JSON.encode!(%{type: "auth", payload: %{token: token}})})

          {:error, :not_configured} ->
            {:error, state}
        end

      {:error, conn, _reason} ->
        {:error, %{state | conn: conn}}
    end
  end

  defp consume_frame(frame, {:ok, state}) do
    case handle_frame(frame, state) do
      {:ok, _state} = next -> {:cont, next}
      {:error, _state} = failed -> {:halt, failed}
    end
  end

  defp handle_frame({:ping, data}, state), do: send_frame(state, {:pong, data})
  defp handle_frame({:close, _, _}, state), do: {:error, state}
  defp handle_frame({:error, _reason}, state), do: {:error, state}

  defp handle_frame({:text, json}, state) do
    case JSON.decode(json) do
      {:ok, %{"type" => "auth_ack"}} when not state.ready ->
        broadcast_connection(:ready)
        {:ok, arm(%{state | ready: true, retry: @first_retry}, @idle_timeout)}

      {:ok, %{"type" => "auth_error"}} ->
        {:error, state}

      {:ok, event} when state.ready ->
        publish(Events.project(event))
        {:ok, state}

      _other ->
        {:ok, state}
    end
  end

  defp handle_frame(_frame, state), do: {:ok, state}

  defp send_frame(state, frame) do
    case WebSocket.encode(state.websocket, frame) do
      {:ok, websocket, bytes} ->
        state = %{state | websocket: websocket}

        case WebSocket.stream_request_body(state.conn, state.ref, bytes) do
          {:ok, conn} -> {:ok, %{state | conn: conn}}
          {:error, conn, _reason} -> {:error, %{state | conn: conn}}
        end

      {:error, _websocket, _reason} ->
        {:error, state}
    end
  end

  defp disconnect(state) do
    cancel(state.timer)
    if state.conn, do: HTTP.close(state.conn)
    if state.ready, do: broadcast_connection(:disconnected)
    Process.send_after(self(), :connect, state.retry)
    %__MODULE__{retry: min(state.retry * 2, @last_retry), tls: state.tls}
  end

  defp broadcast_connection(status) do
    PubSub.broadcast(@pubsub, @status_topic, {:multica_chat_connection, status})
  end

  defp arm(state, ttl) do
    cancel(state.timer)
    tag = make_ref()
    %{state | timer: {Process.send_after(self(), {:deadline, tag}, ttl), tag}}
  end

  defp cancel(nil), do: :ok
  defp cancel({timer, _tag}), do: Process.cancel_timer(timer)
end
