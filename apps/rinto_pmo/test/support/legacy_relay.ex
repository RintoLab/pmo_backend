defmodule RintoPMO.LegacyRelay do
  @moduledoc """
  Creates pre-RINTO-63 relay state for historical receipt, retry and recovery
  regression tests. No production code can select a default bot or admit
  notifications using the retired contract.
  """
  import Ecto.Query, except: [update: 2, update: 3]

  import RintoPMO.Notify,
    only: [admission_lock!: 0, now: 0, lock_bot: 1, update: 2, config: 2, insert_delivery: 3]

  alias RintoPMO.Notify.{Bot, Delivery, Payload}
  alias RintoPMO.Repo
  @window_seconds 60

  def submit(params) do
    with {:ok, payload} <- Payload.normalize(params) do
      digest = Payload.digest(payload)

      Repo.transact(fn -> admit_or_replay(payload, digest) end)
    end
  rescue
    _exception in [DBConnection.ConnectionError, Postgrex.Error, Ecto.ConstraintError] ->
      {:error, :admission_unavailable}
  end

  def set_default(id, version) do
    Repo.transact(fn ->
      admission_lock!()

      with {:ok, bot} <- lock_bot(id),
           :ok <- check_default_candidate(bot, version) do
        Repo.update_all(from(other in Bot, where: other.default and other.id != ^bot.id),
          set: [default: false, updated_at: now()]
        )

        update(bot, default: true)
      end
    end)
  end

  defp check_default_candidate(%Bot{state: "ready", binding_version: version}, version), do: :ok
  defp check_default_candidate(_bot, _version), do: {:error, :bot_not_ready}

  defp admit_or_replay(payload, digest) do
    admission_lock!()

    case Repo.get_by(Delivery, source: payload["source"], event_id: payload["event_id"]) do
      %Delivery{digest: ^digest} = previous -> replay(previous.id)
      %Delivery{} -> {:error, :idempotency_conflict}
      nil -> admit(payload, digest, now())
    end
  end

  defp replay(id) do
    {:ok, previous} = RintoPMO.Notify.receipt(id)
    {:ok, {previous, true}}
  end

  defp admit(payload, digest, now) do
    with true <- Payload.allowed_link?(payload, config(:link_origins, [])),
         %Bot{} = bot <- Repo.one(from bot in Bot, where: bot.default and bot.state == "ready"),
         :ok <- check_rate(now),
         {:ok, delivery} <- insert_delivery(bot, delivery_fields(payload, digest), now) do
      {:ok, {delivery, false}}
    else
      false -> {:error, :invalid_link}
      nil -> {:error, :default_bot_not_ready}
      {:error, {:rate_limited, _seconds}} = error -> error
      {:error, _reason} -> {:error, :admission_unavailable}
    end
  end

  defp delivery_fields(payload, digest) do
    %{
      kind: "business",
      source: payload["source"],
      event_id: payload["event_id"],
      payload: payload,
      digest: digest,
      priority: if(payload["urgency"] == "urgent", do: 1, else: 0)
    }
  end

  defp check_rate(now) do
    cutoff = DateTime.add(now, -@window_seconds)
    max = config(:rate_limit, 5)
    offset = max - 1

    blocking =
      Repo.one(
        from delivery in Delivery,
          where: delivery.kind == "business" and delivery.inserted_at > ^cutoff,
          order_by: [desc: delivery.inserted_at],
          offset: ^offset,
          limit: 1,
          select: delivery.inserted_at
      )

    if blocking do
      release_at = DateTime.add(blocking, @window_seconds)
      remaining_us = DateTime.diff(release_at, now, :microsecond)
      {:error, {:rate_limited, max(1, div(remaining_us + 999_999, 1_000_000))}}
    else
      :ok
    end
  end
end
