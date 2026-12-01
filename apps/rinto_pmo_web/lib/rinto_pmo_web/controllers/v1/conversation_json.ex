defmodule RintoPMOWeb.V1.ConversationJSON do
  alias RintoPMO.Conversations.Conversation

  def index(%{conversations: conversations}) do
    %{data: Enum.map(conversations, &data/1)}
  end

  def show(%{conversation: conversation}) do
    %{data: data(conversation)}
  end

  @doc false
  def data(%Conversation{} = conversation) do
    %{
      id: conversation.id,
      title: conversation.title,
      # Who named it: `manual` is a person's words and is never overwritten,
      # `auto` is the system's guess, `null` means nobody has yet. A client
      # showing "未命名话题" can tell "not named yet" from "named nothing".
      title_source: conversation.title_source,
      actor_id: conversation.actor_id,
      mode: conversation.mode,
      assistant_actor_id: conversation.assistant_actor_id,
      archived_at: conversation.archived_at,
      inserted_at: conversation.inserted_at,
      updated_at: conversation.updated_at
    }
  end
end
