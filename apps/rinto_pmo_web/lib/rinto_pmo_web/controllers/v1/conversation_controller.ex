defmodule RintoPMOWeb.V1.ConversationController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Utils
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.V1.ConversationFilter

  def index(conn, params) do
    with {:ok, filter} <- ConversationFilter.parse(params) do
      conversations = conversations_context().list_conversations(filter)
      render(conn, :index, conversations: conversations)
    end
  end

  def show(conn, %{"id" => id}) do
    conversation = conversations_context().get_conversation!(id)
    render(conn, :show, conversation: conversation)
  end

  # `actor_id` here is who started the topic, which is whoever is calling.
  def create(conn, params) do
    attrs = Map.put(params, "actor_id", ActorToken.current_actor!(conn).id)

    with {:ok, conversation} <- conversations_context().create_conversation(attrs) do
      conn
      |> put_status(:created)
      |> render(:show, conversation: conversation)
    end
  end

  def update(conn, %{"id" => id} = params) do
    context = conversations_context()
    conversation = context.get_conversation!(id)
    attrs = Map.delete(params, "id")

    with {:ok, conversation} <- context.update_conversation(conversation, attrs) do
      render(conn, :show, conversation: conversation)
    end
  end

  @doc """
  Archives a topic without deleting its contents.

  The row stays. A conversation is the only thing that can answer why a
  passage reads the way it does, so it is kept permanently and merely stops
  being presented. Idempotent, and the same HTTP shape documents and projects
  use for the same idea.
  """
  def delete(conn, %{"id" => id}) do
    context = conversations_context()
    conversation = context.get_conversation!(id)

    with {:ok, _conversation} <- context.archive_conversation(conversation) do
      send_resp(conn, :no_content, "")
    end
  end

  @doc """
  Everything this topic has standing, grouped by the document it is against.

  The read behind a review screen for a discussion that changed several
  documents. `GET /documents/{id}/proposals?conversation_id=` answers the same
  question one document at a time, which leaves a client to discover which
  documents to ask about -- and there is nowhere it could learn that except
  from here.

  Fetches the conversation first so that a topic that does not exist is a `404`
  rather than an empty working set. The two are not the same answer: one means
  nothing is standing, the other means the id is wrong.
  """
  def proposals(conn, %{"conversation_id" => conversation_id}) do
    _exists = conversations_context().get_conversation!(conversation_id)
    entries = Utils.module(:documents).conversation_working_set(conversation_id)

    conn
    |> put_view(json: RintoPMOWeb.V1.WorkingSetJSON)
    |> render(:index, entries: entries)
  end

  defp conversations_context, do: Utils.module(:conversations)
end
