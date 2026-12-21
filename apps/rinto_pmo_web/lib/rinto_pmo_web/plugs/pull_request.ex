defmodule RintoPMOWeb.Plugs.PullRequest do
  @moduledoc false

  import Plug.Conn
  alias Plug.Conn.Utils
  alias RintoPMOWeb.NotifyResponse
  alias RintoPMOWeb.Plugs.ActorToken

  @parsers Plug.Parsers.init(
             parsers: [:json],
             json_decoder: {Jason, :decode!, [[objects: :ordered_objects]]}
           )

  def init(opts), do: opts

  def call(conn, _opts) do
    if pull?(conn) do
      started = System.monotonic_time()

      # The query string has no role on this surface; never decode or log it.
      %{conn | query_string: "", query_params: %{}}
      |> put_private(:notification_pull, true)
      |> put_resp_header("cache-control", "no-store")
      |> register_before_send(fn sending ->
        :telemetry.execute(
          [:rinto_pmo, :notification_pull, :stop],
          %{duration: System.monotonic_time() - started},
          %{status: sending.status}
        )

        sending
      end)
      |> ActorToken.call(:notification_pull)
    else
      conn
    end
  end

  defp pull?(%{method: "POST", path_info: [_, _, _, _] = segments}),
    do: Enum.map(segments, &URI.decode/1) == ~w(api v1 notifications pull)

  defp pull?(_), do: false

  @doc false
  def body(conn) do
    with [media] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Utils.content_type(media) do
      conn |> Plug.Parsers.call(@parsers) |> unpack_body()
    else
      _ -> {:error, conn, :invalid_fields}
    end
  rescue
    _error in Plug.Parsers.ParseError -> {:error, conn, :invalid_json}
    _error in Plug.Parsers.RequestTooLargeError -> {:error, conn, :request_too_large}
  end

  defp unpack_body(%{body_params: %Jason.OrderedObject{values: pairs}} = parsed) do
    params = Map.new(pairs)
    safe = discard_params(parsed)

    if map_size(params) == length(pairs),
      do: {:ok, safe, params},
      else: {:error, safe, :invalid_fields}
  end

  defp unpack_body(parsed), do: {:error, discard_params(parsed), :invalid_fields}
  defp discard_params(conn), do: %{conn | params: %{}, body_params: %{}}

  def error(conn, :invalid_fields), do: NotifyResponse.error(conn, :invalid_fields)

  def error(conn, :invalid_json),
    do: NotifyResponse.error(conn, 400, :invalid_json, "The JSON request is malformed.")

  def error(conn, :request_too_large),
    do: NotifyResponse.error(conn, 413, :request_too_large, "The JSON request is too large.")
end
