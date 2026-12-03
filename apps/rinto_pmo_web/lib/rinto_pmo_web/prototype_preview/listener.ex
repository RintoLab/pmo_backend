defmodule RintoPMOWeb.PrototypePreview.Listener do
  @moduledoc """
  Dedicated HTTP surface: never invokes PMO routing, session, CORS or request logging.
  """
  @behaviour Plug
  import Plug.Conn

  alias RintoPMO.WorksetPrototypes
  alias RintoPMO.WorksetPrototypes.Bundle
  alias RintoPMOWeb.PrototypePreview.{Grant, Settings}

  def children do
    case Settings.load() do
      {:ok, %Settings{port: port} = settings} ->
        [
          {Bandit,
           plug: {__MODULE__, settings},
           ip: Settings.bind_ip!(settings),
           port: port,
           startup_log: false}
        ]

      _ ->
        []
    end
  end

  @impl true
  def init(settings), do: settings

  @impl true
  def call(conn, settings) do
    conn = security_headers(conn)

    with true <- conn.host == settings.host and conn.method in ["GET", "HEAD"],
         [] <- get_req_header(conn, "authorization"),
         [] <- get_req_header(conn, "cookie"),
         {:ok, token, path} <- request_path(conn.request_path),
         {:ok, id} <- Grant.verify(token) do
      serve(conn, settings, token, id, path)
    else
      _ -> not_found(conn)
    end
  end

  defp serve(conn, settings, token, id, path) do
    case WorksetPrototypes.fetch_asset(id, path) do
      {:ok, bytes} ->
        source = Grant.prefix(settings, token)

        conn
        |> put_resp_header("access-control-allow-origin", "null")
        |> put_resp_header("content-security-policy", policy(source, settings.frame_origin))
        |> put_resp_header("content-type", content_type(path))
        # Bandit omits the response body for HEAD.
        |> send_resp(200, bytes)

      {:error, :not_found} ->
        not_found(conn)
    end
  end

  defp request_path("/p/" <> rest) do
    case :binary.split(rest, "/") do
      [token, raw] when byte_size(token) in 1..512 ->
        with true <- Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, token),
             {:ok, path} <- decode_path(raw) do
          {:ok, token, path}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp request_path(_), do: :error

  defp decode_path(raw) when byte_size(raw) <= 3 * 512 + 1 do
    # Only an actual trailing slash selects an index. An encoded slash is
    # never a separator and must not alias another named asset.
    raw = if String.ends_with?(raw, "/") or raw == "", do: raw <> "index.html", else: raw
    segments = raw |> String.split("/") |> Enum.map(&URI.decode/1)
    path = Enum.join(segments, "/")

    if not Enum.any?(segments, &String.contains?(&1, "/")) and Bundle.valid_path?(path),
      do: {:ok, path},
      else: :error
  end

  defp decode_path(_), do: :error

  defp security_headers(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("x-content-type-options", "nosniff")
  end

  defp not_found(conn) do
    conn
    |> put_resp_header(
      "content-security-policy",
      "default-src 'none'; sandbox; frame-ancestors 'none'"
    )
    |> put_resp_content_type("text/plain")
    |> send_resp(404, "Not found")
  end

  defp policy(source, frame_origin) do
    Enum.join(
      [
        "default-src 'none'",
        "sandbox allow-scripts",
        "frame-ancestors #{frame_origin}",
        "base-uri 'none'",
        "form-action 'none'",
        "worker-src 'none'",
        "script-src 'unsafe-inline' #{source}",
        "style-src 'unsafe-inline' #{source}",
        "img-src #{source} data: blob:",
        "font-src #{source} data:",
        "media-src #{source} data: blob:",
        "connect-src #{source}"
      ],
      "; "
    )
  end

  defp content_type(path) do
    case Bundle.extension(path) do
      ext when ext in [".html", ".htm"] -> "text/html"
      ext when ext in [".js", ".mjs"] -> "text/javascript"
      "." <> ext -> MIME.type(ext)
      _ -> "application/octet-stream"
    end
  end
end
