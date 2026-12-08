defmodule RintoPMOWeb.MCP.ReferenceTools do
  @moduledoc "Resolve a PMO reference without fetching the input URL."

  alias FastestMCP.Tools.Result
  alias RintoPMO.References.Web
  alias RintoPMOWeb.MCP.{Capabilities, Reply, Schema, Tool}

  @readers %{
    "document" => "document-get_content",
    "block" => "document-get_content",
    "annotation" => "document-get_annotation",
    "proposal" => "document-get_proposal"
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

  defp authorize(type, ctx) do
    # Resolution depends on a published, granted detail tool, not a resource template.
    with {:ok, name} <- Map.fetch(@readers, type),
         true <- Capabilities.tool_available?(ctx, name) do
      :ok
    else
      _ -> {:error, :reference_read_forbidden}
    end
  end

  defp response(%{title: title, web_url: web_url} = identity) do
    label =
      title
      |> to_string()
      |> String.replace(~r/[\r\n]+/, " ")
      |> String.replace(~r/[\\\[\]]/, "\\\\&")

    Result.new("[#{label}](#{web_url})", structured_content: identity)
  end
end
