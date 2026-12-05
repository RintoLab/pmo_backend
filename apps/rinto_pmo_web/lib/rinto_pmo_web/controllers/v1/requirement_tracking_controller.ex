defmodule RintoPMOWeb.V1.RequirementTrackingController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Requirements.{Estimates, Lifecycle, Tracking}
  alias RintoPMOWeb.Plugs.ActorToken

  def transition(conn, %{"id" => id}) do
    actor = ActorToken.current_actor!(conn)
    respond(conn, id, &Lifecycle.transition(&1, actor, :rest, conn.body_params))
  end

  def status_log(conn, %{"id" => id}), do: respond(conn, id, &Tracking.status_log/1)
  def summary(conn, %{"id" => id}), do: respond(conn, id, &Tracking.summary/1)

  def replace_estimate(conn, %{"id" => id}) do
    respond(conn, id, &Estimates.replace(&1, conn.body_params))
  end

  defp respond(conn, value, fun) do
    with {:ok, id} <- uuid(value),
         {:ok, result} <- fun.(id) do
      json(conn, %{data: result})
    end
  end

  defp uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request}
    end
  end
end
