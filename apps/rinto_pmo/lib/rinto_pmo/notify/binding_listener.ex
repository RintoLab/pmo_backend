defmodule RintoPMO.Notify.BindingListener do
  @moduledoc false
  use GenServer, restart: :temporary

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Binding, Vault}

  @startup_timeout 8_000
  @connection_lifetime 601_000

  def start(bot_id, challenge_id) do
    result =
      DynamicSupervisor.start_child(
        RintoPMO.Notify.BindingSupervisor,
        {__MODULE__, {bot_id, challenge_id}}
      )

    case result do
      {:ok, _pid} = started -> started
      {:error, _reason} -> {:error, :binding_helper_unavailable}
    end
  end

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  def activate(pid, version) do
    GenServer.call(pid, {:activate, version}, @startup_timeout + 2_000)
  catch
    :exit, _reason -> {:error, :binding_helper_unavailable}
  end

  @impl true
  def init({bot_id, challenge_id}) do
    case open_helper(bot_id) do
      {:ok, port} ->
        timer = Process.send_after(self(), :startup_timeout, @startup_timeout)

        {:ok,
         %{
           id: bot_id,
           challenge_id: challenge_id,
           port: port,
           startup_timer: timer,
           waiting: nil,
           ready: false,
           active: false
         }}

      {:error, _reason} ->
        {:stop, :binding_helper_unavailable}
    end
  end

  @impl true
  def handle_call({:activate, version}, from, %{ready: false} = state) do
    {:noreply, %{state | waiting: {from, version}}}
  end

  def handle_call({:activate, version}, from, state), do: activate_challenge(state, from, version)

  @impl true
  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    case Jason.decode(line) do
      {:ok, %{"type" => "ready"}} -> ready(state)
      {:ok, %{"type" => "error"}} -> unavailable(state)
      {:ok, %{"type" => "message", "event" => event}} -> on_message(state, event)
      _invalid -> {:noreply, state}
    end
  end

  def handle_info({port, {:exit_status, _status}}, %{port: port} = state), do: unavailable(state)
  def handle_info(:startup_timeout, %{ready: false} = state), do: unavailable(state)
  def handle_info(:expired, state), do: {:stop, :normal, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if Port.info(state.port), do: Port.close(state.port)
    if state.active, do: Binding.close(state.id, state.challenge_id)
    :ok
  end

  defp ready(%{ready: true} = state), do: {:noreply, state}

  defp ready(state) do
    Process.cancel_timer(state.startup_timer)
    Process.send_after(self(), :expired, @connection_lifetime)
    state = %{state | ready: true}

    case state.waiting do
      nil -> {:noreply, state}
      {from, version} -> activate_challenge(state, from, version)
    end
  end

  defp activate_challenge(state, from, version) do
    case Binding.activate(state.id, version, state.challenge_id) do
      {:ok, _challenge} = result ->
        GenServer.reply(from, result)
        {:noreply, %{state | active: true, waiting: nil}}

      {:error, _reason} = error ->
        GenServer.reply(from, error)
        {:stop, :normal, state}
    end
  end

  defp on_message(%{active: true} = state, event) do
    case Binding.accept(state.id, state.challenge_id, event) do
      {:ok, :bound} -> {:stop, :normal, %{state | active: false}}
      {:error, _unrelated} -> {:noreply, state}
    end
  end

  defp on_message(state, _event), do: {:noreply, state}

  defp unavailable(state) do
    if state.waiting do
      {from, _version} = state.waiting
      GenServer.reply(from, {:error, :binding_helper_unavailable})
    end

    {:stop, :normal, state}
  end

  defp open_helper(bot_id) do
    script = Notify.config(:binding_script, default_script())

    with executable when is_binary(executable) <- System.find_executable("node"),
         true <- File.regular?(script),
         {:ok, bot} <- Notify.bot(bot_id),
         {:ok, secret} <- Vault.open(bot.secret, bot.app_id) do
      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :use_stdio,
          {:args, [script]},
          {:line, 4096}
        ])

      Port.command(
        port,
        Jason.encode!(%{app_id: bot.app_id, secret: secret, brand: bot.brand}) <> "\n"
      )

      {:ok, port}
    else
      _unavailable -> {:error, :binding_helper_unavailable}
    end
  rescue
    _exception in [ArgumentError, ErlangError] -> {:error, :binding_helper_unavailable}
  end

  defp default_script do
    :rinto_pmo |> :code.priv_dir() |> List.to_string() |> Path.join("notify/listener.cjs")
  end
end
