defmodule RintoPMOWeb.MCP.DocumentLabelTools do
  @moduledoc "MCP operations on direct label bindings of independent documents."

  alias RintoPMO.Documents
  alias RintoPMO.Knowledge.Labels
  alias RintoPMOWeb.MCP.{Reply, Schema, Tool}

  @document_id Schema.uuid("The non-archived independent document's UUID")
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
      Tool.new("document-list_label_candidates", &__MODULE__.list_candidates/2,
        title: "List document library label candidates",
        description:
          "Lists labels already bound to at least one document in the unfiltered library. " <>
            "Use label-list for the global catalogue.",
        input_schema: Schema.object(%{}),
        annotations: Tool.read_only()
      ),
      Tool.new("document-list_labels", &__MODULE__.list/2,
        title: "List a document's direct labels",
        description: "Lists labels directly bound to a non-archived independent document.",
        input_schema: Schema.object(%{"document_id" => @document_id}, ["document_id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("document-bind_label", &__MODULE__.bind/2,
        title: "Bind an existing label to a document",
        description:
          "Binds a catalogue label without creating a label or revising the document. " <>
            "Repeating the bind returns the same label.",
        input_schema: @binding_schema,
        annotations: @binding_hints
      ),
      Tool.new("document-unbind_label", &__MODULE__.unbind/2,
        title: "Remove a direct label binding from a document",
        description:
          "Removes only the binding, not the catalogue label. Returns unbound: false " <>
            "if the document did not have that label.",
        input_schema: @binding_schema,
        annotations: @binding_hints
      )
    ]
  end

  @doc false
  def list_candidates(_args, _ctx), do: %{labels: Documents.list_library_label_candidates()}

  @doc false
  def list(%{"document_id" => value}, _ctx) do
    Reply.run(fn ->
      with {:ok, id} <- uuid(value, :document_id),
           {:ok, labels} <- Labels.list_for(:document, id) do
        {:ok, %{labels: labels}}
      end
    end)
  end

  @doc false
  def bind(args, _ctx),
    do: with_binding(args, fn id, label_id -> Labels.bind(:document, id, {:id, label_id}) end)

  @doc false
  def unbind(args, _ctx),
    do: with_binding(args, &Labels.unbind(:document, &1, &2))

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
    with true <- byte_size(value) == 36,
         {:ok, id} <- Ecto.UUID.cast(value) do
      {:ok, id}
    else
      _ -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
