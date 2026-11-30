defmodule RintoPMO.Notify.Tokens do
  @moduledoc false
  use GenServer

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Feishu, Vault}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def get(bot_id, rejected \\ nil) do
    case cached(bot_id, rejected) do
      {:ok, _token} = hit ->
        hit

      :miss ->
        GenServer.call(__MODULE__, {:refresh, bot_id, rejected_fingerprint(rejected)}, 15_000)
    end
  end

  @impl true
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def handle_call({:refresh, bot_id, rejected}, _from, state) do
    result =
      case cached_fingerprint(bot_id, rejected) do
        {:ok, _token} = hit -> hit
        :miss -> refresh(bot_id)
      end

    {:reply, result, state}
  end

  defp cached(bot_id, rejected), do: cached_fingerprint(bot_id, rejected_fingerprint(rejected))

  defp cached_fingerprint(bot_id, rejected) do
    now = System.monotonic_time(:second)

    case :ets.lookup(__MODULE__, bot_id) do
      [{^bot_id, token, fingerprint, expires_at}]
      when expires_at > now and fingerprint != rejected ->
        {:ok, token}

      _missing_or_stale ->
        :miss
    end
  end

  defp refresh(bot_id) do
    :ets.delete(__MODULE__, bot_id)

    with {:ok, bot} <- Notify.bot(bot_id),
         {:ok, secret} <- Vault.open(bot.secret, bot.app_id),
         {:ok, token, ttl} <- Feishu.tenant_token(bot, secret) do
      expiry = System.monotonic_time(:second) + max(0, ttl - min(60, div(ttl, 2)))
      :ets.insert(__MODULE__, {bot_id, token, rejected_fingerprint(token), expiry})
      {:ok, token}
    else
      {:error, _missing} -> {:failed, "credentials_unavailable"}
      failure -> failure
    end
  end

  defp rejected_fingerprint(nil), do: nil
  defp rejected_fingerprint(token), do: :crypto.hash(:sha256, token)
end
