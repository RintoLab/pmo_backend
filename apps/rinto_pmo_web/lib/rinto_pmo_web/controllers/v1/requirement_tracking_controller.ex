defmodule RintoPMOWeb.V1.RequirementTrackingController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Requirements.{Estimates, Lifecycle, Tracking}
  alias RintoPMOWeb.Plugs.ActorToken

  def transition(conn, %{"id" => id}) do
    actor = ActorToken.current_actor!(conn)
    respond(conn, id, &Lifecycle.transition(&1, actor, :rest, conn.body_params))
  end

  def status_log(conn, %{"id" => id}), do: respond(conn, id, &Tracking.status_log/1)
  def history(conn, %{"id" => id}), do: respond(conn, id, &Tracking.history/1)
  def summary(conn, %{"id" => id}), do: respond(conn, id, &Tracking.summary/1)

  def request_estimate(conn, %{"id" => id}) do
    actor = ActorToken.current_actor!(conn)
    respond(conn, id, &Estimates.request(&1, actor, conn.body_params), :accepted)
  end

  def estimate_request(conn, %{"id" => id, "request_id" => request_id}) do
    with {:ok, request_id} <- uuid(request_id) do
      respond(conn, id, &Estimates.get(&1, request_id))
    end
  end

  def retry_estimate(conn, %{"id" => id, "request_id" => request_id}) do
    with {:ok, request_id} <- uuid(request_id) do
      actor = ActorToken.current_actor!(conn)
      respond(conn, id, &Estimates.retry(&1, request_id, actor, conn.body_params), :accepted)
    end
  end

  defp respond(conn, value, fun, status \\ :ok) do
    with {:ok, id} <- uuid(value),
         {:ok, result} <- fun.(id) do
      conn |> put_status(status) |> json(%{data: result})
    end
  end

  defp uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request}
    end
  end
end
