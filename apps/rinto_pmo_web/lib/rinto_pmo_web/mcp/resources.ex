defmodule RintoPMOWeb.MCP.Resources do
  @moduledoc false

  alias FastestMCP.Error
  alias FastestMCP.Resources.Content
  alias RintoPMOWeb.MCP.{ResourceAddress, ResourceDetails}

  @mime "application/json"
  @templates [
    {"requirement", "Requirement",
     "Current detail including tracking, direct labels and bound issue references.",
     "/requirements/{id}"},
    {"draft_book", "Draft book", "Book details and Markdown document directory, without bodies.",
     "/draft-books/{id}"},
    {"document", "Document", "Current published Markdown and applicable direct labels.",
     "/documents/{id}"},
    {"block", "Block", "One block in the current published revision.",
     "/documents/{document_id}?block={id}"},
    {"annotation", "Annotation", "One annotation and its replies.",
     "/documents/{document_id}?annotation={id}"},
    {"proposal", "Proposal", "One change snapshot or exact live proposal.",
     "/documents/{document_id}/proposals/{id}"},
    {"fact", "Fact", "Current Fact.", "/facts?fact={id}"},
    {"habit", "Habit", "Current Habit.", "/habits/{id}"},
    {"skill", "Skill", "Current Skill.", "/skills/{id}"},
    {"case", "Case", "Current case and authorized related knowledge.", "/cases/{id}"}
  ]
  @knowledge ~w(fact habit skill)

  def register(server) do
    Enum.reduce(@templates, server, fn {type, name, description, page}, acc ->
      FastestMCP.add_resource_template(
        acc,
        ResourceAddress.uri(type, "{id}"),
        &read(type, &1, &2),
        name: name,
        description: describe(type, description, page),
        mime_type: @mime
      )
    end)
  end

  defp describe(type, description, page) when type in @knowledge do
    full_view =
      if type in ~w(fact habit),
        do: " Includes direct labels. Add view=full for evidence and audit fields.",
        else: ""

    description <>
      " Also accepts the configured PMO HTTPS page #{page}." <>
      " Add include_revisions=true to the URI query to include revision history." <>
      full_view
  end

  defp describe("case", description, page),
    do:
      "#{description} The configured HTTPS path #{page} is accepted. Use scope=content for current editing blocks."

  defp describe(type, description, page),
    do: "#{description} Also accepts the configured PMO HTTPS paths /r/#{type}/{id} and #{page}."

  # Runs after authentication and before FastestMCP matches a published template
  # and filters it against the caller's exact grant. No IO or domain lookup here.
  def route_read(%{method: "resources/read", target: uri} = operation, next) do
    case ResourceAddress.parse(uri) do
      {:ok, {type, id, parent, selectors}} ->
        dispatch(operation, next, ResourceAddress.uri(type, id), parent, selectors)

      :error ->
        {:error, %Error{code: :invalid_params, message: "Invalid PMO resource URI"}}
    end
  end

  def route_read(operation, next), do: next.(operation)

  defp dispatch(operation, next, target, parent, selectors) do
    operation = %{
      operation
      | target: target,
        arguments: %{"parent" => parent, "selectors" => selectors}
    }

    case next.(operation) do
      {:error, %Error{code: code}}
      when code in [:not_found, :filtered, :forbidden, :disabled, :not_visible] ->
        {:error, unavailable()}

      reply ->
        reply
    end
  end

  defp read(type, %{"id" => id, "parent" => parent, "selectors" => selectors}, context) do
    case ResourceDetails.read(type, id, parent, selectors, context) do
      {:ok, payload} ->
        Content.new(payload, uri: ResourceAddress.uri(type, id, selectors), mime_type: @mime)

      {:error, :not_found} ->
        raise unavailable()

      {:error, :knowledge_result_too_large, _details} ->
        raise Error, code: :internal_error, message: "Knowledge resource exceeds the read limit"

      {:error, :case_content_unavailable} ->
        raise Error, code: :internal_error, message: "Case content unavailable"
    end
  rescue
    Ecto.NoResultsError -> reraise unavailable(), __STACKTRACE__
  end

  defp unavailable do
    %Error{code: :not_found, message: "Resource unavailable", details: %{jsonrpc_code: -32_002}}
  end
end
