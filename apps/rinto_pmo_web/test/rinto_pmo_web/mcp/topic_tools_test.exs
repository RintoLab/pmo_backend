defmodule RintoPMOWeb.MCP.TopicToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.ActorsMock
  alias RintoPMO.ConversationsMock
  alias RintoPMO.DocumentsMock
  alias RintoPMOWeb.MCP.Toolsets

  @server Toolsets.server(:pm)

  describe "topic_create" do
    test "creates a cold topic attributed to the caller without messages or an agent", %{
      current_actor: actor
    } do
      expect(ConversationsMock, :create_conversation, fn attrs ->
        assert attrs == %{"title" => "Export review", "actor_id" => actor.id}
        RintoPMO.Conversations.create_conversation(attrs)
      end)

      assert {:ok, %{topic: topic}} =
               call(@server, "topic_create", %{"title" => "Export review"})

      assert topic["title"] == "Export review"
      assert topic["hot"] == false
      conversation = RintoPMO.Conversations.get_conversation!(topic["id"])
      assert conversation.actor_id == actor.id
      assert conversation.title_source == :manual
      assert conversation.pi_session_id == nil
      assert conversation.replay_pending == false
      assert RintoPMO.Conversations.list_messages(conversation, %{}) == []
    end

    test "returns the domain's title length validation" do
      expect(
        ConversationsMock,
        :create_conversation,
        &RintoPMO.Conversations.create_conversation/1
      )

      assert refusal!(call(@server, "topic_create", %{"title" => String.duplicate("x", 256)})) =~
               "title: should be at most 255 character(s)"
    end

    test "refuses a missing title and caller attribution overrides in the schema" do
      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(@server, "topic_create", %{})

      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(@server, "topic_create", %{"title" => 42})

      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(@server, "topic_create", %{
                 "title" => "Export review",
                 "actor_id" => UUIDv7.generate()
               })
    end

    test "refuses creation inside a topic instead of letting it write another one" do
      assert refusal!(
               call(
                 @server,
                 "topic_create",
                 %{"title" => "Another topic"},
                 caller(UUIDv7.generate())
               )
             ) =~ "only write to its own topic"
    end

    test "the returned topic id supports a real proposal without publishing it" do
      document = insert(:document)
      revision = insert(:document_revision, document: document)
      block = insert(:document_block, revision: revision, position: 0, content: "Original")
      assistant = default_assistant()

      expect(
        ConversationsMock,
        :create_conversation,
        &RintoPMO.Conversations.create_conversation/1
      )

      assert {:ok, %{topic: topic}} = call(@server, "topic_create", %{"title" => "Export review"})

      expect(DocumentsMock, :get_document!, &RintoPMO.Documents.get_document!/1)
      expect(DocumentsMock, :propose_block, &RintoPMO.Documents.propose_block/2)
      expect(ConversationsMock, :get_conversation!, &RintoPMO.Conversations.get_conversation!/1)
      expect(ActorsMock, :get_default_assistant, fn -> assistant end)

      assert {:ok, report} =
               call(@server, "doc_propose", %{
                 "document_id" => document.id,
                 "base_revision_id" => revision.id,
                 "block_id" => block.block_id,
                 "body" => "Revised",
                 "topic_id" => topic["id"]
               })

      assert report =~ "awaiting review"
      [proposal] = RintoPMO.Documents.list_proposals(document, %{})
      assert proposal.conversation_id == topic["id"]
      assert proposal.actor_id == assistant.id
      assert proposal.content == "Revised"
      assert RintoPMO.Repo.reload!(block).content == "Original"
      assert RintoPMO.Conversations.get_conversation!(topic["id"]).pi_session_id == nil
    end
  end

  describe "topic_list" do
    test "lists a document's topics with the fields a session needs to choose one" do
      conversation = insert(:conversation, title: "Export discussion")
      document_id = UUIDv7.generate()

      expect(ConversationsMock, :list_conversations, fn filter ->
        assert filter == %{document_id: document_id}
        [conversation]
      end)

      assert {:ok, %{topics: [topic]}} =
               call(@server, "topic_list", %{"document_id" => document_id})

      assert topic["id"] == conversation.id
      assert topic["title"] == "Export discussion"
      assert topic["hot"] == false
      assert topic["updated_at"]
      refute Map.has_key?(topic, "actor_id")
    end

    test "lists every recent topic when no document is named" do
      conversation = insert(:conversation)

      expect(ConversationsMock, :list_conversations, fn filter ->
        assert filter == %{}
        [conversation]
      end)

      assert {:ok, %{topics: [_topic]}} = call(@server, "topic_list", %{})
    end
  end

  describe "topic_messages" do
    test "reads what was said, so a session can confirm it found the right topic" do
      conversation = insert(:conversation, title: "Export discussion")
      message = insert(:message, conversation: conversation, content: "Ship it next week.")

      expect(ConversationsMock, :get_conversation!, fn id ->
        assert id == conversation.id
        conversation
      end)

      expect(ConversationsMock, :list_messages, fn ^conversation, opts ->
        assert opts == %{limit: 20}
        [message]
      end)

      assert {:ok, %{topic: topic, messages: [row]}} =
               call(@server, "topic_messages", %{"topic_id" => conversation.id})

      assert topic["id"] == conversation.id
      assert topic["title"] == "Export discussion"
      assert row["id"] == message.id
      assert row["role"] == "user"
      assert row["content"] == "Ship it next week."
    end
  end
end
