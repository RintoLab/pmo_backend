defmodule RintoPMOWeb.MCP.TopicTools do
  @moduledoc """
  Finding or creating the topic a piece of work belongs to.

  A local session starts outside any topic. The model asks what the work is,
  then looks for the discussion it came from; a proposal written after that
  lands in that topic, where a person reviews it on the web. These tools answer
  that question -- which topics touched this document, and what was said in
  one. When the work has no existing discussion, a local session can create a
  cold topic for proposals without starting an assistant or publishing changes.
  """

  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Params
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.ConversationFilter
  alias RintoPMOWeb.V1.ConversationJSON
  alias RintoPMOWeb.V1.MessageFilter
  alias RintoPMOWeb.V1.MessageJSON

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  @doc false
  def tools do
    [
      Tool.new("topic_create", &__MODULE__.topic_create/2,
        title: "Create a topic",
        description:
          "Creates a cold topic for work that has no existing discussion. Returns its id " <>
            "and title; pass the id as topic_id to doc_propose. Does not start a model, " <>
            "send a message, or publish document changes: proposals still need human " <>
            "review. Only available outside a topic-bound connection; reuse your own " <>
            "topic inside one.",
        input_schema:
          Schema.object(
            %{
              "title" => Schema.string("The topic's title, at most 255 characters")
            },
            ["title"]
          )
      ),
      Tool.new("topic_list", &__MODULE__.topic_list/2,
        title: "List topics",
        description:
          "Lists unarchived topics, newest first. With `document_id`, only the topics " <>
            "that discussed that document or something in it -- the way to find the " <>
            "discussion a change belongs in. Without it, every recent topic, which is " <>
            "what to read when the question names a topic by its title.",
        input_schema:
          Schema.object(%{
            "document_id" => Schema.uuid("Only topics whose messages referenced this document")
          }),
        annotations: Tool.read_only()
      ),
      Tool.new("topic_messages", &__MODULE__.topic_messages/2,
        title: "Read a topic's messages",
        description:
          "Reads a topic's messages in order, with the documents and records each one " <>
            "cited. Use it to confirm a topic is the right one before proposing a change " <>
            "into it. `limit` bounds the page; `after_position` continues after the last " <>
            "message read.",
        input_schema:
          Schema.object(
            %{
              "topic_id" => Schema.uuid("The topic's id"),
              "limit" => Schema.integer("How many messages, 1 to 200", minimum: 1, maximum: 200),
              "after_position" => Schema.integer("Only messages after this position", minimum: 0)
            },
            ["topic_id"]
          ),
        annotations: Tool.read_only()
      )
    ]
  end

  @doc false
  def topic_create(args, ctx) do
    Reply.run(fn ->
      with {:ok, nil} <- creation_scope(ctx),
           {:ok, conversation} <-
             conversations().create_conversation(
               args
               |> Map.take(~w(title))
               |> Map.put("actor_id", Caller.actor(ctx).id)
             ) do
        %{"data" => topic} = Reply.as_json(ConversationJSON.show(%{conversation: conversation}))

        {:ok, %{topic: Map.take(topic, ~w(id title hot))}}
      end
    end)
  end

  @doc false
  def topic_list(args, _ctx) do
    Reply.run(fn ->
      with {:ok, filter} <- ConversationFilter.parse(Params.stringify(args)) do
        conversations = conversations().list_conversations(filter)

        %{"data" => rows} =
          Reply.as_json(ConversationJSON.index(%{conversations: conversations}))

        {:ok, %{topics: Enum.map(rows, &Map.take(&1, ~w(id title hot updated_at)))}}
      end
    end)
  end

  @doc false
  def topic_messages(%{"topic_id" => topic_id} = args, _ctx) do
    Reply.run(fn ->
      conversation = conversations().get_conversation!(topic_id)

      with {:ok, opts} <- MessageFilter.parse(message_params(args)) do
        messages = conversations().list_messages(conversation, opts)

        %{"data" => rows} = Reply.as_json(MessageJSON.index(%{messages: messages}))
        %{"data" => topic} = Reply.as_json(ConversationJSON.show(%{conversation: conversation}))

        {:ok,
         %{
           topic: Map.take(topic, ~w(id title hot)),
           messages:
             Enum.map(rows, &Map.take(&1, ~w(id role actor_id content position refs inserted_at)))
         }}
      end
    end)
  end

  defp message_params(args) do
    %{"limit" => Map.get(args, "limit", 20)}
    |> put_if("after_position", Map.get(args, "after_position"))
    |> Params.stringify()
  end

  defp creation_scope(ctx) do
    case Caller.conversation_id(ctx) do
      nil ->
        {:ok, nil}

      topic_id ->
        Reply.input_error(
          "this connection is inside topic #{topic_id}; a topic's process can only write " <>
            "to its own topic, not create another one"
        )
    end
  end

  defp put_if(params, _key, nil), do: params
  defp put_if(params, key, value), do: Map.put(params, key, value)

  defp conversations, do: Utils.module(:conversations)
end
