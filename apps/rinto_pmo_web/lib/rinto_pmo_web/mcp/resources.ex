defmodule RintoPMOWeb.MCP.Resources do
  @moduledoc false

  alias FastestMCP.Error
  alias FastestMCP.Resources.Content
  alias RintoPMOWeb.MCP.{ResourceAddress, ResourceDetails}

  @mime "application/json"
  @templates [
    {"requirement", "Requirement",
     "Current detail including tracking, direct labels and bound issue references. Add ?page=content to the canonical URI to read the current body in pages without history access.",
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
    {"case", "Case", "Current case and authorized related knowledge.", "/cases/{id}"}
  ]
  @knowledge ~w(fact habit)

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
    description <>
      " Also accepts the configured PMO HTTPS page #{page}." <>
      " Add include_revisions=true to the URI query to include revision history." <>
      " Includes direct labels. Use page=history with include_revisions=true, or page=content with view=full and the exact revision_id."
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

      error ->
        raise_read_error(error)
    end
  rescue
    Ecto.NoResultsError -> reraise unavailable(), __STACKTRACE__
  end

  defp raise_read_error({:error, code}) when code in [:not_found, :forbidden, :unauthorized] do
    raise unavailable()
  end

  defp raise_read_error({:error, :knowledge_read_changed}) do
    raise Error,
      code: :invalid_params,
      message: "The knowledge snapshot changed. Read it again.",
      details: %{code: "knowledge_read_changed"}
  end

  defp raise_read_error({:error, :content_read_changed}) do
    raise Error,
      code: :invalid_params,
      message: "Current content changed",
      details: %{code: "content_read_changed"}
  end

  defp raise_read_error({:error, :content_result_too_large}) do
    raise Error,
      code: :invalid_params,
      message: "Resource exceeds the inline read limit",
      details: %{code: "content_result_too_large"}
  end

  defp raise_read_error({:error, :content_result_too_large, %{page: "content"} = details}) do
    raise Error,
      code: :invalid_params,
      message: "Read complete current content with page=content",
      details: Map.put(details, :code, "content_result_too_large")
  end

  defp raise_read_error({:error, :content_result_too_large, details}) do
    raise Error,
      code: :invalid_params,
      message: "Resource exceeds the inline read limit",
      details: Map.put(details, :code, "content_result_too_large")
  end

  defp raise_read_error({:error, :bad_request}) do
    raise Error, code: :invalid_params, message: "Invalid current content cursor"
  end

  defp raise_read_error({:error, :content_integrity_error}) do
    raise Error, code: :internal_error, message: "Content could not be read consistently"
  end

  defp raise_read_error({:error, :case_content_unavailable}) do
    raise Error, code: :internal_error, message: "Case content unavailable"
  end

  defp raise_read_error({:error, :knowledge_result_too_large, details}) do
    raise Error,
      code: :invalid_params,
      message: "Knowledge resource exceeds the read limit",
      details: Map.put(details, :code, "knowledge_result_too_large")
  end

  defp unavailable do
    %Error{code: :not_found, message: "Resource unavailable", details: %{jsonrpc_code: -32_002}}
  end
end
