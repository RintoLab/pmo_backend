defmodule RintoPMO.MulticaChat.ImageSend do
  @moduledoc """
  Binds referenced chat images before doing the normal Multica send. The
  attachment commit records the user's send action, not acceptance by Multica.
  """

  alias RintoPMO.Attachments.ChatImages
  alias RintoPMO.MulticaChat.Client
  alias RintoPMO.References.Proposals

  @spec send(String.t(), String.t(), String.t(), String.t()) ::
          Client.result(map())
          | {:error,
             :image_invalid
             | :image_not_ready
             | :image_snapshot_unavailable
             | :image_binding_unavailable}
          | {:error, atom(), map()}
  def send(actor_id, session_id, submission_id, content)
      when is_binary(content) and content != "" do
    with :ok <- validate_id(session_id),
         :ok <- validate_id(submission_id),
         :ok <- Proposals.before_forward(content),
         :ok <- ChatImages.bind_for_send(actor_id, content) do
      Client.send_message(session_id, content, submission_id)
    end
  end

  def send(_actor_id, _session_id, _submission_id, _content), do: {:error, :invalid_request}

  defp validate_id(id) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> :ok
      :error -> {:error, :invalid_request}
    end
  end

  defp validate_id(_), do: {:error, :invalid_request}
end
