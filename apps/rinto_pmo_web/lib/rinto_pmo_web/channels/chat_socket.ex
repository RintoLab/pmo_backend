defmodule RintoPMOWeb.ChatSocket do
  @moduledoc "Browser socket using the existing PMO actor token, never the Multica PAT."
  use Phoenix.Socket

  alias RintoPMO.Actors

  channel "chat:*", RintoPMOWeb.ChatChannel

  @impl true
  def connect(params, socket, _connect_info) do
    case Actors.authenticate(params["token"]) do
      {:ok, actor} -> {:ok, assign(socket, :current_actor, actor)}
      {:error, _reason} -> :error
    end
  end

  @impl true
  def id(socket), do: "actor_socket:#{socket.assigns.current_actor.id}"
end
