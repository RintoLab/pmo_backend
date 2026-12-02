defmodule RintoPMOWeb.V1.NotifyAdminController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Binding, Onboarding, Retirement}
  alias RintoPMOWeb.NotifyResponse

  plug :relay_enabled
  plug :no_cache

  def index(conn, _params), do: json(conn, %{bots: Enum.map(Notify.bots(), &bot_view/1)})

  def show(conn, %{"id" => id}), do: respond(conn, Notify.bot(id), 200, &bot_view/1)

  def delete(conn, %{"id" => id}) do
    case Retirement.delete(id) do
      {:ok, :deleted} -> send_resp(conn, 204, "")
      {:error, reason} -> NotifyResponse.error(conn, reason)
    end
  end

  def create_registration(conn, _params) do
    case conn.body_params do
      %{"name" => name} = fields when map_size(fields) == 1 ->
        respond(conn, Onboarding.start_registration(name), 201, &registration_view/1)

      _invalid ->
        NotifyResponse.error(conn, :invalid_fields)
    end
  end

  def registration(conn, %{"id" => id}) do
    respond(conn, Onboarding.registration(id), 200, &registration_view/1)
  end

  def challenge(conn, %{"id" => id}) do
    binding_action(conn, id, &Binding.begin/2, 201, & &1)
  end

  def revoke(conn, %{"id" => id}) do
    binding_action(conn, id, &Onboarding.revoke_binding/2, 200, &bot_view/1)
  end

  def test_delivery(conn, %{"id" => id}) do
    binding_action(conn, id, &Onboarding.test_delivery/2, 202, &bot_view/1)
  end

  defp binding_action(conn, id, action, status, presenter) do
    case conn.body_params do
      %{"binding_version" => version} = fields
      when is_integer(version) and version >= 0 and map_size(fields) == 1 ->
        respond(conn, action.(id, version), status, presenter)

      _invalid ->
        NotifyResponse.error(conn, :invalid_fields)
    end
  end

  defp respond(conn, {:ok, value}, status, presenter),
    do: conn |> put_status(status) |> json(presenter.(value))

  defp respond(conn, {:error, code}, _status, _presenter), do: NotifyResponse.error(conn, code)

  defp bot_view(bot) do
    fields =
      Map.take(bot, [:id, :name, :state, :binding_version, :test_id, :error_code])

    challenge_expires_at =
      if bot.challenge_digest && DateTime.after?(bot.challenge_expires_at, Notify.now()),
        do: bot.challenge_expires_at

    Map.put(fields, :challenge_expires_at, challenge_expires_at)
  end

  defp registration_view(session) do
    session
    |> Map.take([:id, :name, :state, :bot_id, :expires_at, :error_code])
    |> Map.put(:verification_url, if(session.state == "pending", do: session.verification_url))
    |> Map.put(:poll_after, if(session.state == "pending", do: session.poll_after))
  end

  defp relay_enabled(conn, opts), do: NotifyResponse.enabled(conn, opts)
  defp no_cache(conn, _opts), do: put_resp_header(conn, "cache-control", "no-store")
end
