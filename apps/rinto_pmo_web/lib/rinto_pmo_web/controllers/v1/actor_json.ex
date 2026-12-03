defmodule RintoPMOWeb.V1.ActorJSON do
  alias RintoPMO.Actors.Actor

  def index(%{actors: actors}) do
    %{data: Enum.map(actors, &data/1)}
  end

  def show(%{actor: actor}) do
    %{data: data(actor)}
  end

  @doc false
  def data(%Actor{} = actor) do
    %{
      id: actor.id,
      kind: actor.kind,
      source: actor.source,
      name: actor.name,
      description: actor.description,
      avatar_url: actor.avatar_url,
      enabled: actor.enabled,
      default: actor.default,
      inserted_at: actor.inserted_at,
      updated_at: actor.updated_at
    }
  end
end
