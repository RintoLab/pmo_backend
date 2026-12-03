defmodule RintoPMO.EventBus.KnowledgeApproval do
  @moduledoc """
  Authenticates a trusted bot adapter, not arbitrary Feishu event JSON.

  The adapter signs only after receiving an authenticated Feishu card callback
  for its bot. The signature never appears on a card. The recorded PMO delivery
  selects both the signing principal and the only action the proof may approve.
  """

  use RintoPMO, :context

  alias RintoPMO.EventBus.{Attempt, Delivery, Instance, KnowledgeCard, Receipt, Target}
  alias RintoPMO.Notify.Bot

  @clock_window_seconds 120

  def authenticate([delivery, message, timestamp, signature], operation, params) do
    with {:ok, delivery} <- cast_delivery(delivery),
         true <- byte_size(message) in 1..256,
         true <- fresh?(timestamp),
         {:ok, proof} <- decode(signature),
         {%Bot{} = bot, event} <- delivered_card(delivery, message),
         {:ok, secret} <- Bot.credential(bot),
         true <- :crypto.hash_equals(mac(secret, delivery, message, timestamp), proof),
         {:ok, ^operation, expected} <- KnowledgeCard.action(event),
         true <- expected == params do
      {:ok, %{actor_id: nil, channel: "feishu_bot", channel_subject: bot.id}}
    else
      _ -> {:error, :unauthorized}
    end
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

  defp delivered_card(delivery, message) do
    Repo.one(
      from d in delivered_message(delivery, message),
        join: target in Target,
        on: target.id == d.target_id,
        join: bot in Bot,
        on: bot.id == target.bot_id and bot.binding_version == target.binding_version,
        join: i in Instance,
        on: i.id == d.instance_id,
        join: receipt in Receipt,
        on: receipt.id == i.receipt_id,
        where: target.enabled and target.current and target.channel == "feishu",
        where: bot.state == "ready" and is_nil(bot.deleted_at) and receipt.source == "pmo",
        select: {bot, map(receipt, [:type, :payload])}
    )
  end

  defp delivered_message(delivery, message) do
    from d in Delivery,
      join: a in Attempt,
      on: a.delivery_id == d.id and a.number == d.attempts,
      where: d.id == ^delivery and d.channel == "feishu" and d.outcome == "succeeded",
      where: a.state == "succeeded" and fragment("?->>'message_id' = ?", a.detail, ^message)
  end
end
