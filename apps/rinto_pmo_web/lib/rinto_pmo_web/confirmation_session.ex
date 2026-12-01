defmodule RintoPMOWeb.ConfirmationSession do
  @moduledoc false

  import Plug.Conn

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Repo

  @cookie "__Secure-rinto_confirmation"
  @cookie_path "/api/v1"
  @salt "rinto-pmo knowledge confirmation"
  @lifetime 15 * 60
  @attempts 5
  @window_seconds 60

  @spec configured?() :: boolean()
  def configured? do
    match?({:ok, _settings}, configured_settings(config()))
  end

  def create(conn, credential) do
    with {:ok, settings} <- settings(conn),
         :ok <- allow_attempt(settings.actor.id),
         :ok <- check_credential(credential, settings.digest) do
      csrf = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

      cookie =
        Phoenix.Token.encrypt(conn, @salt, %{
          actor_id: settings.actor.id,
          origin: settings.origin,
          credential_check: settings.digest,
          csrf_check: hash(csrf)
        })

      conn =
        put_resp_cookie(conn, @cookie, cookie,
          http_only: true,
          secure: true,
          same_site: "Strict",
          path: @cookie_path,
          max_age: @lifetime
        )

      {:ok, conn, %{csrf_token: csrf, expires_in: @lifetime}}
    end
  end

  def authorize(conn) do
    with {:ok, settings} <- settings(conn),
         {:ok, session} <- verified_cookie(conn),
         true <- session.actor_id == settings.actor.id and session.origin == settings.origin,
         true <- Plug.Crypto.secure_compare(session.credential_check, settings.digest),
         [csrf] <- get_req_header(conn, "x-csrf-token"),
         true <- Plug.Crypto.secure_compare(session.csrf_check, hash(csrf)) do
      {:ok, settings.actor}
    else
      _ -> {:error, :confirmation_required}
    end
  end

  defp verified_cookie(conn) do
    conn = fetch_cookies(conn)
    Phoenix.Token.decrypt(conn, @salt, conn.req_cookies[@cookie], max_age: @lifetime)
  end

  defp settings(conn) do
    settings = config()

    with [origin] <- get_req_header(conn, "origin"),
         true <- origin == settings[:origin],
         true <- https?(conn, settings[:trusted_proxy_ip]) do
      configured_settings(settings)
    else
      _ -> {:error, :confirmation_required}
    end
  end

  defp config, do: Application.get_env(:rinto_pmo_web, __MODULE__, [])

  defp configured_settings(settings) do
    with origin when is_binary(origin) <- settings[:origin],
         true <- valid_https_origin?(origin),
         {:ok, id} <- Ecto.UUID.cast(settings[:actor_id]),
         digest_hex when is_binary(digest_hex) <- settings[:credential_sha256],
         {:ok, <<_::256>> = digest} <- Base.decode16(digest_hex, case: :mixed),
         %Actor{kind: :human, enabled: true} = actor <- Repo.get(Actor, id) do
      {:ok, %{actor: actor, origin: origin, digest: digest}}
    else
      _ -> {:error, :confirmation_required}
    end
  end

  defp valid_https_origin?(origin) do
    match?(
      {:ok,
       %URI{scheme: "https", host: host, path: nil, query: nil, fragment: nil, userinfo: nil}}
      when is_binary(host) and host != "",
      URI.new(origin)
    )
  end

  defp https?(%{scheme: :https}, _trusted_proxy_ip), do: true

  defp https?(conn, trusted_proxy_ip) when is_tuple(trusted_proxy_ip) do
    conn.remote_ip == trusted_proxy_ip and get_req_header(conn, "x-forwarded-proto") == ["https"]
  end

  defp https?(_conn, _trusted_proxy_ip), do: false

  defp check_credential(credential, digest)
       when is_binary(credential) and byte_size(credential) == 64 do
    with {:ok, <<_::256>>} <- Base.decode16(credential, case: :mixed),
         true <- Plug.Crypto.secure_compare(hash(credential), digest) do
      :ok
    else
      _ -> {:error, :confirmation_required}
    end
  end

  defp check_credential(_credential, _digest), do: {:error, :confirmation_required}
  defp hash(value), do: :crypto.hash(:sha256, value)

  # One database counter per configured human across IPs and web nodes.
  defp allow_attempt(actor_id) do
    {:ok, result} =
      Repo.query(
        """
        INSERT INTO confirmation_rate_limit (actor_id, window_started_at, attempts)
        VALUES ($1, timezone('UTC', now()), 1)
        ON CONFLICT (actor_id) DO UPDATE
        SET window_started_at = CASE
              WHEN confirmation_rate_limit.window_started_at <= EXCLUDED.window_started_at - $2 * interval '1 second'
              THEN EXCLUDED.window_started_at ELSE confirmation_rate_limit.window_started_at END,
            attempts = CASE
              WHEN confirmation_rate_limit.window_started_at <= EXCLUDED.window_started_at - $2 * interval '1 second'
              THEN 1 ELSE confirmation_rate_limit.attempts + 1 END
        WHERE confirmation_rate_limit.attempts < $3
           OR confirmation_rate_limit.window_started_at <= EXCLUDED.window_started_at - $2 * interval '1 second'
        """,
        [Ecto.UUID.dump!(actor_id), @window_seconds, @attempts]
      )

    case result.num_rows do
      1 -> :ok
      0 -> {:error, :confirmation_rate_limited, %{retry_after_seconds: @window_seconds}}
    end
  end
end
