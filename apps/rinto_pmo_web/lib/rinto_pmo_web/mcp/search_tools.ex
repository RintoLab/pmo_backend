defmodule RintoPMOWeb.MCP.SearchTools do
  @moduledoc """
  Finding things by what they mean.

  The tool is `rinto-pmo search` over MCP, calling what
  `RintoPMOWeb.V1.SearchController` calls: `RintoPMO.Search.search/2`, with the
  controller's own parameter parser (`RintoPMOWeb.V1.SearchParams`) reading the
  same scope and limits. Results are rendered by `SearchJSON`, whose `uri` is
  the address to paste into a body rather than one assembled from parts.

  Unlike the list tools, this does not enumerate: one `type` per call, because
  there is no ranked order across kinds.
  """

  alias RintoPMO.Documents.Document
  alias RintoPMO.Search
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Params
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.SearchJSON
  alias RintoPMOWeb.V1.SearchParams

  @kinds Document.kinds() |> Enum.map(&Atom.to_string/1) |> Enum.sort()

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  @doc false
  def tools do
    [
      Tool.new("search", &__MODULE__.search/2,
        title: "Search by meaning",
        description:
          "Finds things by what they mean rather than by what they are called. `type` is " <>
            "required and names one kind of thing: annotation, block, conversation, " <>
            "document, project or task. Each result's `uri` is the address to write into a " <>
            "document -- copy it, never assemble one from an id. `kind` and " <>
            "`requirement_id` narrow documents, blocks and annotations only. Archived " <>
            "things are left out unless `include_archived` is true.",
        input_schema:
          Schema.object(
            %{
              "q" => %{
                "type" => "string",
                "minLength" => 1,
                "description" => "What to find, in natural language"
              },
              "type" => %{
                "type" => "string",
                "enum" => Search.searchable_types(),
                "description" => "The one kind of thing to search"
              },
              "project_id" => Schema.uuid("Only this project's content"),
              "kind" =>
                Schema.enum("Document purpose, for documents, blocks and annotations", @kinds),
              "requirement_id" => Schema.string("A requirement id, or the words none and all"),
              "limit" => Schema.integer("How many results to return", minimum: 1),
              "recall_limit" =>
                Schema.integer("How deep the candidate set goes, before reranking", minimum: 1),
              "include_archived" => Schema.boolean("Include archived results")
            },
            ["q", "type"]
          ),
        annotations: Tool.read_only()
      )
    ]
  end

  @doc false
  def search(%{"q" => query} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, opts} <- SearchParams.parse(Params.stringify(args)),
           {:ok, results} <- Utils.module(:search).search(query, opts) do
        %{"data" => rows} = Reply.as_json(SearchJSON.index(%{results: results}))
        {:ok, %{results: rows}}
      end
    end)
  end
end
