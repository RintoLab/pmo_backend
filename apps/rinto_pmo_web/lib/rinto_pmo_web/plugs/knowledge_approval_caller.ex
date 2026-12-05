defmodule RintoPMOWeb.Plugs.KnowledgeApprovalCaller do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  alias RintoPMO.EventBus.KnowledgeApproval
  alias RintoPMOWeb.{ErrorJSON, Plugs.ActorToken}

  @headers ~w(x-rinto-approval-delivery x-rinto-approval-message x-rinto-approval-timestamp x-rinto-approval-signature)
  @token_header "x-rinto-fact-card-token"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, :fact_card_ingress) do
    case get_req_header(conn, @token_header) do
      [] -> conn
      tokens -> fact_card_ingress(conn, tokens)
    end
  end

  def call(%{assigns: %{fact_card_grant: _grant}} = conn, _opts), do: conn

  def call(conn, _opts) do
    case Enum.map(@headers, &get_req_header(conn, &1)) do
      [[], [], [], []] ->
        ActorToken.call(conn, [])

      headers ->
        # The controller verifies the proof against its exact path and body
        # before calling any domain command. Never fall back to the bearer
        # route if even one bot proof header was presented.
        conn = Enum.reduce(@headers, conn, &delete_req_header(&2, &1))
        assign(conn, :knowledge_approval_proof, headers)
    end
  end

  # At the endpoint, before method override, parsers and request telemetry.
  # Only the projected grant survives; malformed credentials never downgrade
  # to legacy bot proof or to the ordinary bearer path.
  defp fact_card_ingress(conn, tokens) do
    headers = Enum.map(@headers, &get_req_header(conn, &1))

    conn =
      Enum.reduce([@token_header, "authorization" | @headers], conn, &delete_req_header(&2, &1))

    result =
      case {tokens, headers} do
        {[token], [[delivery], [message], [timestamp], [signature]]} ->
          KnowledgeApproval.authenticate_fact_card(
            [delivery, message, timestamp, signature, token],
            conn.method,
            conn.request_path
          )

        _invalid ->
          {:error, :unauthorized}
      end

    case result do
      {:ok, operation, params, audit} ->
        assign(conn, :fact_card_grant, {operation, params, audit})

      {:error, code} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_content_type("application/json")
        |> send_resp(401, JSON.encode!(ErrorJSON.render("401.json", %{code: code})))
        |> halt()
    end
  end

  def audit(%{assigns: %{fact_card_grant: {operation, expected, audit}}}, operation, params) do
    scope =
      if operation == :fact_request_exploration, do: Map.delete(params, "question"), else: params

    if scope == expected, do: {:ok, audit}, else: {:error, :unauthorized}
  end

  def audit(%{assigns: %{fact_card_grant: _mismatch}}, _operation, _params),
    do: {:error, :unauthorized}

  def audit(
        %{assigns: %{knowledge_approval_proof: [[delivery], [message], [ts], [mac]]}},
        operation,
        params
      ),
      do: KnowledgeApproval.authenticate([delivery, message, ts, mac], operation, params)

  def audit(%{assigns: %{knowledge_approval_proof: _invalid}}, _operation, _params),
    do: {:error, :unauthorized}

  def audit(conn, _operation, _params),
    do: {:ok, %{actor_id: ActorToken.current_actor!(conn).id, channel: "http_api"}}
end
