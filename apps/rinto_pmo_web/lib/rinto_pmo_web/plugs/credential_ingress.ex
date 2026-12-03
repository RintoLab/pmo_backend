defmodule RintoPMOWeb.Plugs.CredentialIngress do
  @moduledoc "Verifies sensitive route credentials before Phoenix instrumentation can see them."
  @behaviour Plug

  import Plug.Conn

  alias RintoPMO.Actors
  alias RintoPMOWeb.{ErrorJSON, MCP.Caller}

  @impl Plug
  def init(opts), do: opts

  @doc false
  def surface(%{path_info: [first | rest]}) do
    case {URI.decode(first), rest} do
      {"mcp", _} ->
        :mcp

      {"api", [version, collection | _]} ->
        if URI.decode(version) == "v1" and URI.decode(collection) == "mcp-tokens", do: :management

      _other ->
        nil
    end
  end

  def surface(_conn), do: nil

  @impl Plug
  def call(
        %{assigns: %{trusted_mcp_manager: true, current_actor: %{source: :human}}} = conn,
        :require_management
      ),
      do: conn

  def call(conn, :require_management), do: refuse(conn, 404, :not_found)
  def call(conn, _opts), do: authenticate(conn, surface(conn))

  defp authenticate(conn, :mcp) do
    authorization = conn |> singleton_authorization() |> Caller.lookup()

    conn
    |> delete_req_header("authorization")
    |> assign(:mcp_authorization, authorization)
  end

  defp authenticate(conn, :management) do
    header = singleton_authorization(conn)

    conn =
      conn
      |> delete_req_header("authorization")
      |> put_resp_header("cache-control", "no-store")

    with true <- trusted_peer?(conn),
         "Bearer " <> token when token != "" <- header,
         {:ok, %{source: :human} = actor} <- Actors.authenticate(token) do
      conn |> assign(:current_actor, actor) |> assign(:trusted_mcp_manager, true)
    else
      false -> refuse(conn, 404, :not_found)
      _invalid -> refuse(conn, 401, :unauthorized)
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      conn
      |> delete_req_header("authorization")
      |> put_resp_header("cache-control", "no-store")
      |> refuse(503, :mcp_token_store_unavailable)
  end

  defp authenticate(conn, nil), do: conn

  # Match the socket peer, not an address or Host taken from forwarded headers.
  defp trusted_peer?(conn) do
    %{address: address} = get_peer_data(conn)
    address in Application.get_env(:rinto_pmo_web, :mcp_token_management_peers, [])
  end

  defp singleton_authorization(conn) do
    case get_req_header(conn, "authorization") do
      [header] -> header
      _absent_or_repeated -> nil
    end
  end

  defp refuse(conn, status, code) do
    conn =
      if status == 401, do: put_resp_header(conn, "www-authenticate", "Bearer"), else: conn

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(ErrorJSON.render("#{status}.json", %{code: code})))
    |> halt()
  end
end
