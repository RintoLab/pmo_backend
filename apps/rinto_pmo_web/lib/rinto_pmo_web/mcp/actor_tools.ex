defmodule RintoPMOWeb.MCP.ActorTools do
  @moduledoc """
  Discovering the actors available for attribution and task assignment.
  """

  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.ActorJSON

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  @doc false
  def tools do
    [
      Tool.new("actor_list", &__MODULE__.actor_list/2,
        title: "List actors",
        description:
          "Lists the actual actors configured in this installation, including their ids, " <>
            "names, sources, kinds and enabled state. Use these ids when assigning work; do not " <>
            "assume an actor's identity even when there is only one person.",
        input_schema: Schema.object(%{}),
        annotations: Tool.read_only()
      )
    ]
  end

  @doc false
  def actor_list(_args, _ctx) do
    Reply.run(fn ->
      actors = Utils.module(:actors).list_actors()
      %{"data" => rows} = Reply.as_json(ActorJSON.index(%{actors: actors}))

      {:ok, %{actors: rows}}
    end)
  end
end
