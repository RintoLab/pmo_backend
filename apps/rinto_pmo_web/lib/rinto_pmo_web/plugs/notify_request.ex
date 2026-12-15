defmodule RintoPMOWeb.Plugs.NotifyRequest do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn
  alias Plug.Conn.Utils
  alias RintoPMOWeb.NotifyResponse

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "POST", path_info: ["webhooks", _]} = conn, _) do
    limit = if get_req_header(conn, "x-gitea-event") == [], do: 16_384, else: 8_000_000

    # Bandit may return :more at the exact chunk boundary. Look ahead one
    # byte and keep the updated connection so overflow can be drained.
    case read_body(conn, length: limit + 1) do
      {:ok, raw, conn} when byte_size(raw) <= limit ->
        parse(conn, raw)

      {status, _, conn} when status in [:more, :ok] ->
        conn |> NotifyResponse.error(:invalid_fields) |> halt()

      {:error, _} ->
        bad_json(conn)
    end
  end

  def call(conn, _), do: conn

  # Keep the payload out of merged params (including _method overrides).
  # Shape errors are checked after address lookup, unlike broken JSON.
  defp parse(conn, raw) do
    with [media] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Utils.content_type(media),
         {:ok, %Jason.OrderedObject{} = object} <- Jason.decode(raw, objects: :ordered_objects) do
      parsed(conn, unpack(object))
    else
      {:error, %Jason.DecodeError{}} -> bad_json(conn)
      _ -> parsed(conn, nil)
    end
  catch
    :duplicate_key -> parsed(conn, nil)
  end

  defp parsed(conn, body), do: assign(%{conn | body_params: %{}}, :inbound_body, body)

  defp unpack(%Jason.OrderedObject{values: pairs}) do
    Enum.reduce(pairs, %{}, fn {key, value}, map ->
      if Map.has_key?(map, key), do: throw(:duplicate_key)
      Map.put(map, key, unpack(value))
    end)
  end

  defp unpack(list) when is_list(list), do: Enum.map(list, &unpack/1)
  defp unpack(value), do: value

  defp bad_json(conn) do
    conn |> NotifyResponse.error(400, :invalid_json, "The JSON request is malformed.") |> halt()
  end
end
