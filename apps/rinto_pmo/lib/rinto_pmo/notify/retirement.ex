defmodule RintoPMO.Notify.Retirement do
  @moduledoc "Removes a bot from PMO without removing its delivery evidence or the Feishu application."
  import Ecto.Query

  alias RintoPMO.EventBus.{Delivery, NotificationRule, Rule, Target}
  alias RintoPMO.Notify
  alias RintoPMO.Notify.ApprovalListeners
  alias RintoPMO.Notify.Delivery, as: RelayDelivery
  alias RintoPMO.Repo

  @active_jobs ~w(available scheduled executing retryable)
  @bus_terminal ~w(succeeded failed unconfirmed)
  @relay_terminal ~w(sent failed unknown)

  def delete(id) do
    ApprovalListeners.transact_paused(id, fn ->
      with {:ok, bot} <- Notify.lock_bot(id),
           :ok <- removable(bot.id) do
        retire(bot)
      end
    end)
  end

  defp removable(id) do
    rules = references(id)
    in_flight = bus_in_flight?(id) or relay_in_flight?(id)
    details = %{rules: rules, in_flight: in_flight}

    cond do
      rules != [] -> {:error, {:bot_in_use, details}}
      in_flight -> {:error, {:bot_delivery_in_flight, details}}
      true -> :ok
    end
  end

  defp references(id) do
    Repo.all(
      from r in Rule,
        join: t in Target,
        on: t.id == r.target_id,
        left_join: n in NotificationRule,
        on: n.id == r.rule_id,
        where: t.bot_id == ^id,
        distinct: true,
        select: %{
          id: type(fragment("coalesce(?, ?)", n.id, r.id), :binary_id),
          name: coalesce(n.name, fragment("? || ' / ' || ?", r.source, r.type)),
          enabled: coalesce(n.enabled, r.enabled)
        }
    )
    |> Enum.sort_by(&{&1.name, &1.id})
  end

  defp bus_in_flight?(id) do
    Repo.exists?(
      from d in Delivery,
        join: t in Target,
        on: t.id == d.target_id,
        left_join: j in Oban.Job,
        on: j.id == d.job_id,
        where: t.bot_id == ^id and (d.outcome not in @bus_terminal or j.state in @active_jobs)
    )
  end

  defp relay_in_flight?(id) do
    Repo.exists?(
      from d in RelayDelivery,
        left_join: j in Oban.Job,
        on: j.id == d.dispatch_job_id,
        where: d.bot_id == ^id and (d.status not in @relay_terminal or j.state in @active_jobs)
    )
  end

  defp retire(bot) do
    now = Notify.now()
    # Keep identity rows for foreign keys. Remove access to the discarded binding and credential.
    with {:ok, _} <-
           Notify.update(bot,
             deleted_at: now,
             updated_at: now,
             secret: <<>>,
             open_id: nil,
             tenant_key: nil,
             state: "needs_binding",
             default: false,
             challenge_id: nil,
             challenge_digest: nil,
             challenge_expires_at: nil
           ) do
      Repo.update_all(from(t in Target, where: t.bot_id == ^bot.id), set: [enabled: false])
      {:ok, :deleted}
    end
  end
end
