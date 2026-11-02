defmodule RintoPMOWeb.MCP.TopicToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.ConversationsMock
  alias RintoPMOWeb.MCP.Toolsets

  @server Toolsets.server(:pm)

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
