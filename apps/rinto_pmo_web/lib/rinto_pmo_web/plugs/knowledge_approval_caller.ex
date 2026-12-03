defmodule RintoPMOWeb.Plugs.KnowledgeApprovalCaller do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  alias RintoPMO.EventBus.KnowledgeApproval
  alias RintoPMOWeb.Plugs.ActorToken

  @headers ~w(x-rinto-approval-delivery x-rinto-approval-message x-rinto-approval-timestamp x-rinto-approval-signature)

  @impl true
  def init(opts), do: opts

  @impl true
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
