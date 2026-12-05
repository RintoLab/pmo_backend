defmodule RintoPMO.EventBus.KnowledgeApproval do
  @moduledoc """
  Authenticates a trusted bot adapter, not arbitrary Feishu event JSON.

  The adapter signs only after receiving an authenticated Feishu card callback
  for its bot. Its proof never appears on a card. Fact actions additionally
  require the separate, pre-issued PMO action credential.
  """

  use RintoPMO, :context

  alias RintoPMO.Actors

  alias RintoPMO.EventBus.{
    Attempt,
    Delivery,
    FactCardAction,
    Instance,
    KnowledgeCard,
    Receipt,
    Target
  }

  alias RintoPMO.Notify.Bot

  @clock_window_seconds 120

  def authenticate([delivery, message, timestamp, signature], operation, params) do
    with {:ok, delivery} <- cast_delivery(delivery),
         true <- byte_size(message) in 1..256,
         true <- fresh?(timestamp),
         {:ok, proof} <- decode(signature),
         {%Bot{} = bot, event} <- Repo.one(delivered_card(delivery, message, :legacy)),
         {:ok, secret} <- Bot.credential(bot),
         true <- :crypto.hash_equals(mac(secret, delivery, message, timestamp), proof),
         {:ok, ^operation, expected} <- KnowledgeCard.action(event),
         true <- expected == params do
      {:ok, %{actor_id: nil, channel: "feishu_bot", channel_subject: bot.id}}
    else
      _ -> {:error, :unauthorized}
    end
  end

  @doc "Authenticate the original POST and project its scope without retaining either credential."
  def authenticate_fact_card([delivery, message, timestamp, signature, token], "POST", path) do
    with {:ok, secret, event} <- callback(delivery, message, timestamp, signature, token),
         {:ok, target} <- FactCardAction.candidate(event),
         {:ok, operation, params} <-
           FactCardAction.authorize(
             secret,
             delivery,
             path,
             target,
             token,
             System.system_time(:second)
           ),
         {:ok, owner} <- Actors.get_unique_human() do
      audit = %{
        actor_id: owner.id,
        channel: "feishu_card_single_owner",
        channel_subject: message
      }

      {:ok, operation, params, audit}
    else
      {:error, :fact_card_expired} = expired -> expired
      _invalid -> {:error, :unauthorized}
    end
  end

  def authenticate_fact_card(_headers, _method, _path), do: {:error, :unauthorized}

  defp callback(delivery, message, timestamp, signature, token) do
    with {:ok, ^delivery} <- cast_delivery(delivery),
         true <- byte_size(message) in 1..256 and byte_size(token) in 66..77,
         true <- fresh?(timestamp),
         {:ok, proof} <- decode(signature),
         {%Bot{} = bot, event} <- Repo.one(delivered_card(delivery, message, :fact_card)),
         {:ok, secret} <- Bot.credential(bot),
         true <-
           :crypto.hash_equals(card_mac(secret, [delivery, message, timestamp, token]), proof) do
      {:ok, secret, event}
    else
      _invalid -> {:error, :unauthorized}
    end
  end

  defp card_mac(secret, scope) do
    key = :crypto.mac(:hmac, :sha256, secret, "pmo:feishu:fact-card-callback:v1")
    :crypto.mac(:hmac, :sha256, key, Jason.encode!(scope))
  end

  defp cast_delivery(delivery) when byte_size(delivery) == 36, do: Ecto.UUID.cast(delivery)
  defp cast_delivery(_delivery), do: :error

  defp fresh?(timestamp) when byte_size(timestamp) in 1..12 do
    case Integer.parse(timestamp) do
      {seconds, ""} -> abs(System.system_time(:second) - seconds) <= @clock_window_seconds
      _ -> false
    end
  end

  defp fresh?(_timestamp), do: false

  defp decode(signature) when byte_size(signature) == 64,
    do: Base.decode16(signature, case: :lower)

  defp decode(_signature), do: :error

  defp mac(secret, delivery, message, timestamp) do
    key = :crypto.mac(:hmac, :sha256, secret, "pmo:feishu:knowledge-approval:v1")
    data = Jason.encode!([delivery, message, timestamp])
    :crypto.mac(:hmac, :sha256, key, data)
  end

  defp delivered_card(delivery, message, mode) do
    query =
      from d in delivered_message(delivery, message),
        join: target in Target,
        on: target.id == d.target_id,
        join: bot in Bot,
        on: bot.id == target.bot_id,
        join: i in Instance,
        on: i.id == d.instance_id,
        join: receipt in Receipt,
        on: receipt.id == i.receipt_id,
        where: target.channel == "feishu",
        where: bot.state == "ready" and is_nil(bot.deleted_at) and receipt.source == "pmo",
        select: {bot, map(receipt, [:type, :payload])}

    # The legacy authorization is unchanged. New Fact cards bind to the
    # original delivery and bot, not the recipient or its current binding.
    if mode == :legacy do
      where(
        query,
        [_d, _attempt, target, bot],
        target.enabled and target.current and bot.binding_version == target.binding_version
      )
    else
      query
    end
  end

  defp delivered_message(delivery, message) do
    from d in Delivery,
      join: a in Attempt,
      on: a.delivery_id == d.id and a.number == d.attempts,
      where: d.id == ^delivery and d.channel == "feishu" and d.outcome == "succeeded",
      where: a.state == "succeeded" and fragment("?->>'message_id' = ?", a.detail, ^message)
  end
end
