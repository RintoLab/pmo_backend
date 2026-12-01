defmodule RintoPMO.MulticaChat.Events do
  @moduledoc false

  @terminal_task_events ~w(task:completed task:failed task:cancelled)

  def project(%{"type" => "task:message", "payload" => payload}) do
    case payload do
      %{"task_id" => task, "type" => "text", "seq" => seq, "content" => text}
      when is_binary(task) and is_integer(seq) and seq >= 0 and is_binary(text) ->
        # The upstream text frame does not reliably include a chat session ID.
        # Only channels that have verified a task belongs to their session join this topic.
        {:task, task, :text, %{task_id: task, seq: seq, content: text}}

      _other ->
        :ignore
    end
  end

  def project(%{"type" => type, "payload" => %{"task_id" => task}})
      when type in @terminal_task_events and is_binary(task),
      do: {:task, task, :terminal, %{task_id: task}}

  def project(%{
        "type" => "chat:message",
        "payload" => %{"chat_session_id" => id, "role" => "user"} = payload
      })
      when is_binary(id) do
    case message(payload, "user") do
      nil -> :ignore
      message -> {:session, id, :message, message}
    end
  end

  def project(%{
        "type" => "chat:done",
        "payload" => %{"chat_session_id" => id, "task_id" => task} = payload
      })
      when is_binary(id) and is_binary(task),
      do: {:session, id, :done, %{task_id: task, message: message(payload, "assistant")}}

  def project(%{
        "type" => "chat:session_deleted",
        "payload" => %{"chat_session_id" => id}
      })
      when is_binary(id),
      do: {:session, id, :deleted, %{}}

  def project(_other), do: :ignore

  defp message(
         %{
           "chat_session_id" => session,
           "message_id" => message,
           "content" => content,
           "created_at" => created_at
         } = payload,
         role
       )
       when is_binary(session) and is_binary(message) and is_binary(content) and
              is_binary(created_at) do
    %{
      "id" => message,
      "chat_session_id" => session,
      "role" => role,
      "task_id" => payload["task_id"],
      "content" => content,
      "created_at" => created_at,
      "message_kind" => payload["message_kind"]
    }
  end

  defp message(_other, _role), do: nil
end
