defmodule RintoPMOWeb.MCP.DocumentCatalogTools do
  @moduledoc false

  alias RintoPMO.Documents
  alias RintoPMO.Documents.{Categories, NativeSearch, Scope}
  alias RintoPMOWeb.MCP.{Capabilities, Reply, Schema, Tool}
  alias RintoPMOWeb.V1.DocumentRevisionJSON

  @doc_ref Schema.uuid("Document ID")

  def tools do
    [
      Tool.new("document-list_categories", &__MODULE__.list_categories/2,
        title: "List document categories",
        description: "List categories in display order.",
        annotations: Tool.read_only(),
        input_schema: Schema.object(%{})
      ),
      Tool.new("document-set_category", &__MODULE__.set_category/2,
        title: "Set an independent document's category",
        description: "Changes only the category; explicit null clears it.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @doc_ref,
              "scope" => Schema.enum("Actual document scope", ["native"]),
              "scope_binding_id" => Schema.nullable(Schema.uuid("Observed binding")),
              "category_id" => Schema.nullable(Schema.uuid("Category ID or null"))
            },
            ~w(document_id scope scope_binding_id category_id)
          )
      ),
      Tool.new("document-list_revisions", &__MODULE__.list_revisions/2,
        title: "List published document revisions",
        description: "Revision summaries only; never returns working copies.",
        annotations: Tool.read_only(),
        input_schema: Schema.object(%{"document_id" => @doc_ref}, ["document_id"])
      ),
      Tool.new("document-search", &__MODULE__.search/2,
        title: "Search scoped published document content",
        description:
          "Returns scoped matches and their real revision/block/byte location. Document-content read permission is also required.",
        annotations: Tool.read_only(),
        input_schema:
          Schema.object(
            %{
              "q" => Schema.string("Search phrase"),
              "type" => Schema.enum("Target", ~w(document block annotation)),
              "scope" => Schema.enum("Ownership scope", ~w(native requirement)),
              "requirement_id" => Schema.uuid("Target ID when searching one requirement"),
              "limit" => Schema.integer("Result limit", minimum: 1, maximum: 50)
            },
            ~w(q type scope)
          )
      )
    ]
  end

  def list_categories(_args, _ctx),
    do: Reply.run(fn -> {:ok, %{categories: Enum.map(Categories.list(), &Categories.view/1)}} end)

  def set_category(%{"document_id" => id} = attrs, _ctx) do
    Reply.run(fn ->
      with {:ok, document} <- Categories.assign(id, attrs) do
        {:ok,
         %{
           document_id: id,
           category_id: document.category_id,
           scope: "native",
           scope_binding_id: document.scope_binding_id
         }}
      end
    end)
  end

  def list_revisions(%{"document_id" => id}, _ctx) do
    Reply.run(fn ->
      document = Documents.get_document!(id)

      if Scope.ownership(document) in [:native, :requirement] do
        {:ok,
         %{
           document_id: id,
           revisions:
             Enum.map(Documents.list_revisions(document), &DocumentRevisionJSON.summary/1)
         }}
      else
        {:error, :not_found, %{}}
      end
    end)
  end

  def search(%{"q" => q, "type" => type} = args, ctx) do
    Reply.run(fn ->
      with :ok <- may_read(ctx, type),
           {:ok, scope} <- search_scope(args) do
        NativeSearch.search(q, Keyword.merge([type: type, limit: args["limit"]], scope))
      end
    end)
  end

  defp may_read(ctx, type) do
    if Capabilities.tool_available?(ctx, "document-get_content") and
         (type != "annotation" or Capabilities.tool_available?(ctx, "document-get_annotation")),
       do: :ok,
       else: {:error, :forbidden, %{}}
  end

  defp search_scope(%{"scope" => "native"} = args) when not is_map_key(args, "requirement_id"),
    do: {:ok, []}

  defp search_scope(%{"scope" => "requirement", "requirement_id" => id}),
    do: {:ok, [requirement_id: id]}

  defp search_scope(_args),
    do: {:error, :validation_error, %{scope: ["native or an explicit requirement target"]}}
end
