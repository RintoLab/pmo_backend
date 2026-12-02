defmodule RintoPMOWeb.NotifyResponse do
  @moduledoc false

  import Plug.Conn

  @errors %{
    not_retryable: {409, "Only a definite terminal failure can be retried."},
    unknown_event: {422, "The event type is not registered."},
    invalid_event_id: {422, "The event ID is invalid."},
    destination_blocked: {422, "The webhook destination is not allowed."},
    key_unavailable: {503, "The destination encryption key is unavailable."},
    invalid_fields: {422, "The request fields are invalid."},
    invalid_link: {422, "The link must use an allowed HTTPS origin."},
    not_found: {404, "The requested record does not exist."},
    idempotency_conflict: {409, "This source and event ID were accepted with different content."},
    default_bot_not_ready: {503, "The default Feishu bot is not ready."},
    admission_unavailable:
      {503, "The notification could not be accepted. Retry with the same key."},
    rate_limited: {429, "The recipient's rolling notification quota is full."},
    bot_in_use: {409, "The bot is still referenced by notification rules."},
    bot_delivery_in_flight: {409, "The bot has deliveries in flight."},
    bot_not_ready: {409, "The binding has changed or the Feishu bot is not ready."},
    stale_binding: {409, "The binding has changed. Reload the bot before continuing."},
    invalid_challenge: {409, "The binding challenge is no longer active."},
    binding_in_progress: {409, "A binding challenge is already active for this bot."},
    binding_helper_unavailable: {503, "The Feishu binding listener is unavailable."},
    credentials_unavailable: {503, "The relay credential store is unavailable."},
    registration_unavailable: {503, "Feishu registration is unavailable. Try a new session."},
    relay_disabled: {503, "The notification relay is disabled on this deployment."}
  }

  def error(conn, {code, details}) do
    {status, message} = Map.fetch!(@errors, code)
    error(conn, status, code, message, details)
  end

  def error(conn, code) do
    {status, message} = Map.get(@errors, code, @errors.admission_unavailable)
    code = if Map.has_key?(@errors, code), do: code, else: :admission_unavailable
    error(conn, status, code, message)
  end

  def error(conn, status, code, message, details \\ nil) do
    request_id = conn |> get_resp_header("x-request-id") |> List.first()

    error = %{code: code, message: message, request_id: request_id}
    error = if details, do: Map.put(error, :details, details), else: error

    conn
    |> put_status(status)
    |> Phoenix.Controller.json(%{error: error})
  end

  def receipt(delivery) do
    Map.take(delivery, [:id, :status, :attempts, :next_attempt_at, :sent_at, :error_code])
  end

  def enabled(conn, _opts) do
    if RintoPMO.Notify.config(:enabled, false),
      do: conn,
      else: conn |> error(:relay_disabled) |> halt()
  end
end
