defmodule RintoPMOWeb.V1.ChatController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Actors
  alias RintoPMO.Attachments
  alias RintoPMO.MulticaChat.{Client, ImageSend, Message}
  alias RintoPMOWeb.ErrorJSON
  alias RintoPMOWeb.Plugs.ActorToken

  def prepare_image_upload(conn, params) do
    actor = ActorToken.current_actor!(conn)

    case Attachments.prepare_chat_image_upload(
           actor.id,
           params["filename"],
           params["content_type"]
         ) do
      {:ok, grant} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> respond({:ok, grant}, 201)

      {:error, :storage_unavailable} ->
        {:error, :chat_image_storage_unavailable}

      error ->
        error
    end
  end

  def agents(conn, _params) do
    agents =
      Enum.map(Actors.list_multica_agents(), fn actor ->
        Map.take(actor, [:id, :name, :description, :avatar_url, :archived_at, :kind, :source])
      end)

    respond(conn, {:ok, agents})
  end

  def index(conn, _params), do: respond(conn, Client.sessions())
  def show(conn, %{"id" => id}), do: respond(conn, Client.get_session(id))

  def create(conn, %{"agent_id" => agent_id}),
    do: respond(conn, Client.create_session(agent_id), 201)

  def create(conn, _params), do: respond(conn, {:error, :invalid_request})

  def messages(conn, %{"id" => id} = params) do
    cursor =
      case Map.take(params, ~w(before_created_at before_id)) do
        %{"before_created_at" => time, "before_id" => key} -> %{"created_at" => time, "id" => key}
        partial when map_size(partial) == 0 -> nil
        _partial -> :invalid
      end

    respond(conn, Client.messages(id, cursor))
  end

  def send_message(
        conn,
        %{"id" => id, "content" => content, "submission_id" => submission} = params
      ) do
    result =
      with {:ok, text} <- Message.content(content, Map.get(params, "refs", [])) do
        ImageSend.send(ActorToken.current_actor!(conn).id, id, submission, text)
      end

    respond(conn, result, 201)
  end

  def send_message(conn, _params), do: respond(conn, {:error, :invalid_request})

  def submission(conn, %{"id" => id, "submission_id" => submission}) do
    result = ImageSend.status(ActorToken.current_actor!(conn).id, id, submission)
    conn |> put_resp_header("cache-control", "no-store") |> respond(result)
  end

  defp respond(conn, result, code \\ 200)
  defp respond(conn, {:ok, value}, code), do: conn |> put_status(code) |> json(%{data: value})

  defp respond(conn, {:pending, value}, _code),
    do: conn |> put_status(202) |> json(%{data: value})

  defp respond(conn, {:error, reason}, _code) do
    code = ErrorJSON.chat_code(reason)
    status = ErrorJSON.status!(code)

    conn
    |> put_status(status)
    |> put_view(json: ErrorJSON)
    |> render("#{status}.json", code: code, details: %{})
  end
end
