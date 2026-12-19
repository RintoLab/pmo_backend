defmodule RintoPMOWeb.MCP.ReferenceTools do
  @moduledoc "Pure format conversion between internal PMO URIs and stable HTTPS links."

  alias RintoPMO.References.Web
  alias RintoPMOWeb.MCP.{Reply, Schema, Tool}

  def register(server) do
    schema =
      Schema.object(
        %{
          "input" =>
            Schema.string(
              "A canonical rinto://<type>/<UUID> URI, local stable https://<origin>/r/<type>/<UUID> URL, or exact current PMO page HTTPS URL"
            )
        },
        ["input"]
      )

    Tool.register(server, [
      Tool.new("link-convert", &__MODULE__.convert/2,
        description:
          "Convert between canonical rinto:// URIs (for document bodies) and stable local HTTPS /r/ URLs (for URL fields) " <>
            "across six supported types: draft_book, requirement, document, block, annotation, proposal. " <>
            "Also accepts exact current PMO page URLs under the configured HTTPS origin (e.g. rinto://draft_book/01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c15). " <>
            "Pure format conversion only: does not read business objects, return titles, or verify existence or parent ownership.",
        input_schema: schema,
        annotations: Tool.read_only()
      )
    ])
  end

  def convert(%{"input" => input}, _ctx) do
    Reply.run(fn ->
      with {:ok, converted} <- Web.convert(input) do
        Reply.as_json(converted)
      end
    end)
  end
end
