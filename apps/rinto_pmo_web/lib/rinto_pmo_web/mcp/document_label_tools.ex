defmodule RintoPMOWeb.MCP.DocumentLabelTools do
  @moduledoc "MCP operations on direct label bindings of native and dedicated documents."

  alias RintoPMO.Knowledge.Labels
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @document_id Schema.uuid(
                 "Any readable document's UUID (native document or dedicated content_document_id)"
               )
  @read_schema Schema.object(%{"document_id" => @document_id}, ~w(document_id))
  @binding_schema Schema.object(
                    %{
                      "document_id" => @document_id,
                      "label_id" => Schema.uuid("An existing catalogue label's UUID")
                    },
                    ~w(document_id label_id)
                  )
  @binding_hints %{readOnlyHint: false, destructiveHint: false, idempotentHint: true}

  @doc false
  def tools do
    [
      Tool.new("document-get_labels", &__MODULE__.get_labels/2,
        title: "Read direct labels of a document",
        description:
          "Returns direct document labels and whether the caller can currently modify them. " <>
            "Works for native documents and dedicated content_document_id hosts when the caller can read the host.",
        input_schema: @read_schema,
        annotations: Tool.read_only()
      ),
      Tool.new("document-bind_label", &__MODULE__.bind/2,
        title: "Bind an existing label to a document",
        description:
          "Binds a catalogue label to a native or dedicated document without creating a label or revising content. " <>
            "Requires the matching native or host-domain label bind grant. Repeating the bind returns the same label.",
        input_schema: @binding_schema,
        annotations: @binding_hints
      ),
      Tool.new("document-unbind_label", &__MODULE__.unbind/2,
        title: "Remove a direct label binding from a document",
        description:
          "Removes only the binding, not the catalogue label. Requires the matching native or host-domain label unbind grant. " <>
            "Returns unbound: false if the document did not have that label.",
        input_schema: @binding_schema,
        annotations: @binding_hints
      )
    ]
  end

  @doc false
  def get_labels(%{"document_id" => value}, ctx) do
    Reply.run(fn ->
      with {:ok, id} <- uuid(value, :document_id),
           {:ok, result} <- Labels.read_document(Caller.document_caller(ctx), id) do
        {:ok, result}
      end
    end)
  end

  @doc false
  def bind(args, ctx) do
    with_binding(args, fn id, label_id ->
      Labels.bind_document(Caller.document_caller(ctx), id, label_id, error_mode: :mcp)
    end)
  end

  @doc false
  def unbind(args, ctx) do
    with_binding(args, fn id, label_id ->
      Labels.unbind_document(Caller.document_caller(ctx), id, label_id, error_mode: :mcp)
    end)
  end

  defp with_binding(%{"document_id" => value, "label_id" => label_value}, operation) do
    Reply.run(fn ->
      with {:ok, id} <- uuid(value, :document_id),
           {:ok, label_id} <- uuid(label_value, :label_id) do
        operation.(id, label_id)
      end
      |> Reply.label_write()
    end)
  end

  defp uuid(value, field) do
    with true <- is_binary(value) and byte_size(value) == 36,
         {:ok, id} <- Ecto.UUID.cast(value) do
      {:ok, id}
    else
      _ -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
