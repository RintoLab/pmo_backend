defmodule RintoPMOWeb.MCP.ReferenceTools do
  @moduledoc "Resolve and read a PMO resource without fetching the input URL."

  alias FastestMCP.Tools.Result
  alias RintoPMO.References.Web
  alias RintoPMO.{Requirements, Utils}

  alias RintoPMOWeb.MCP.{
    Capabilities,
    DocumentEditTools,
    DocumentTools,
    Reply,
    Schema,
    Tool,
    WorksetTools
  }

  alias RintoPMOWeb.V1.{DocumentJSON, RequirementJSON}

  @readers %{
    "document" => "document-get_content",
    "block" => "document-get_content",
    "annotation" => "document-get_annotation",
    "proposal" => "document-get_proposal",
    "requirement" => "requirement_show",
    "draft_book" => "workset_show"
  }

  def register(server) do
    schema =
      Schema.object(
        %{
          "input" =>
            Schema.string(
              "A rinto URI, local stable HTTPS URL, or exact current PMO page HTTPS URL"
            )
        },
        ["input"]
      )

    Tool.register(server, [
      Tool.new("reference-resolve", &__MODULE__.resolve/2,
        description:
          "Resolve a PMO reference to a canonical URI and titled web link, not its body. " <>
            "Requires access to the corresponding detail tool.",
        input_schema: schema,
        annotations: Tool.read_only()
      ),
      Tool.new("reference_read", &__MODULE__.read/2,
        description:
          "Read the exact PMO resource. Also requires the corresponding detail tool grant.",
        input_schema: schema,
        annotations: Tool.read_only()
      )
    ])
  end

  def resolve(%{"input" => input}, ctx) do
    Reply.run(fn ->
      with {:ok, identity, _target} <- Web.resolve(input, &authorize(&1, ctx)) do
        response(identity)
      end
    end)
  end

  def read(%{"input" => input}, ctx) do
    Reply.run(fn ->
      with {:ok, identity, target} <- Web.resolve(input, &authorize(&1, ctx)),
           {:ok, resource} <- resource(identity, target, ctx) do
        identity |> Map.put(:resource, resource) |> response()
      end
    end)
  end

  defp authorize(type, ctx) do
    if Capabilities.tool_available?(ctx, Map.fetch!(@readers, type)),
      do: :ok,
      else: {:error, :reference_read_forbidden}
  end

  defp resource(%{type: "document", id: id}, _target, _ctx), do: {:ok, document_detail(id)}

  defp resource(%{type: "block", id: id}, target, _ctx) do
    doc = document_detail(target.document_id)

    case Enum.find(doc.latest_revision.blocks, &(&1.block_id == id)) do
      nil ->
        {:error, :not_found}

      block ->
        {:ok, Map.merge(block, %{document_id: doc.id, revision_id: doc.latest_revision.id})}
    end
  end

  defp resource(%{type: "annotation", id: id}, target, ctx) do
    DocumentTools.get_annotation(
      %{"document_id" => target.document_id, "annotation_id" => id},
      ctx
    )
    |> detail_result()
  end

  defp resource(%{type: "proposal", id: id}, target, ctx) do
    DocumentEditTools.get_proposal(
      %{"document_id" => target.document_id, "proposal_id" => id},
      ctx
    )
    |> detail_result()
  end

  defp resource(%{type: "requirement", id: id}, _target, _ctx) do
    requirement = Requirements.get_requirement_detail!(id)
    documents = Utils.module(:documents).list_documents(%{requirement_id: id})

    %{data: detail} =
      RequirementJSON.show(%{
        requirement: requirement,
        documents: documents,
        multica_issues: Requirements.list_multica_issues(requirement)
      })

    {:ok, detail}
  end

  defp resource(%{type: "draft_book", id: id}, _target, ctx) do
    WorksetTools.workset_show(%{"workset_id" => id}, ctx) |> detail_result()
  end

  defp detail_result(%Result{} = refusal), do: refusal
  defp detail_result(resource), do: {:ok, resource}

  defp document_detail(id) do
    DocumentJSON.show(%{document: Utils.module(:documents).get_document!(id)}).data
  end

  defp response(%{title: title, web_url: web_url} = identity) do
    label =
      title
      |> to_string()
      |> String.replace(~r/[\r\n]+/, " ")
      |> String.replace(~r/[\\\[\]]/, "\\\\&")

    markdown = "[#{label}](#{web_url})"

    content =
      case identity do
        %{resource: resource} -> [markdown, JSON.encode!(resource)]
        _ -> markdown
      end

    Result.new(content, structured_content: identity)
  end
end
