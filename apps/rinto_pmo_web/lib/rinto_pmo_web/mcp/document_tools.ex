defmodule RintoPMOWeb.MCP.DocumentTools do
  @moduledoc "MCP tools for document metadata, discussions and backlinks."

  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.NativeDocuments
  alias RintoPMO.Documents.OwnerPolicy
  alias RintoPMO.Documents.Scope
  alias RintoPMO.Documents.ScopeTransfer
  alias RintoPMO.References
  alias RintoPMO.Reviews.Authority
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.DocumentCatalogTools
  alias RintoPMOWeb.MCP.DocumentEditTools
  alias RintoPMOWeb.MCP.DocumentLabelTools
  alias RintoPMOWeb.MCP.Params
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.AnnotationFilter
  alias RintoPMOWeb.V1.AnnotationJSON
  alias RintoPMOWeb.V1.BacklinkJSON
  alias RintoPMOWeb.V1.DocumentFilter
  alias RintoPMOWeb.V1.DocumentJSON
  alias RintoPMOWeb.V1.LabelFilterParams

  @document_id %{"type" => "string", "description" => "The document's id"}

  @kinds Document.kinds() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
  @statuses Document.statuses() |> Enum.map(&Atom.to_string/1) |> Enum.sort()

  @doc false
  def register(server), do: Tool.register(server, tools())

  @doc false
  def tools do
    [
      Tool.new("document-list", &__MODULE__.list/2,
        title: "List documents",
        description:
          "Lists unarchived documents, pinned first and then newest first. Filters do not " <>
            "infer ownership: without `requirement_id`, only documents belonging to no " <>
            "requirement are listed, and `all` includes the rest. Absent status includes " <>
            "drafts.",
        input_schema:
          Schema.object(%{
            "status" => Schema.enum("Only this state", @statuses),
            "kind" => Schema.enum("Only this purpose", @kinds),
            "requirement_id" => Schema.string("A requirement id, or the words none and all"),
            "label_ids" =>
              Schema.array(
                "Filter by direct document label UUIDs (1-50); requires tool:document-get_labels",
                Schema.uuid("Label UUID"),
                min_items: 1,
                max_items: 50
              ),
            "label_match" => Schema.enum("Match any or all label_ids (default any)", ~w(any all))
          }),
        annotations: Tool.read_only()
      ),
      Tool.new("document-create", &__MODULE__.create_document/2,
        title: "Create a document",
        description:
          "Creates independent published content with scope=native, or a legacy draft when you " <>
            "explicitly supply its requirement_id. Title is separate from the Markdown body. Only " <>
            "legacy normalizes Markdown layout. dry_run previews without creating anything.",
        input_schema:
          Schema.object(
            %{
              "scope" =>
                Schema.enum("Choose independent or requirement creation", ~w(native requirement)),
              "category_id" =>
                Schema.nullable(
                  Schema.uuid("Independent document category; requires the category-bind grant")
                ),
              "title" => Schema.string("The document's title"),
              "body" => Schema.string("The document as Markdown"),
              "kind" => Schema.enum("The document's purpose", @kinds),
              "requirement_id" => Schema.uuid("The requirement it belongs to"),
              "change_summary" => Schema.string("What this records, for the revision log"),
              "dry_run" => Schema.boolean("Report the block split without creating anything")
            },
            ["title", "body"]
          )
      ),
      Tool.new("document-classify", &__MODULE__.classify_document/2,
        title: "Classify a document",
        description:
          "Changes a requirement document's purpose or owning requirement without revising its content. " <>
            "Use its observed scope, binding, head, mode and status. Request detachment explicitly; " <>
            "unsafe transfers of legacy documents are refused.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "kind" => Schema.enum("The document's purpose", @kinds),
              "requirement_id" =>
                Schema.nullable(Schema.string("New requirement UUID, none or null")),
              "scope" => Schema.enum("Observed scope", ~w(native requirement)),
              "scope_binding_id" => Schema.nullable(Schema.uuid("Observed binding")),
              "base_revision_id" => Schema.uuid("Observed head"),
              "expected_requirement_id" => Schema.nullable(Schema.uuid("Observed requirement")),
              "expected_mode" => Schema.enum("Observed mode", ~w(direct manual read_only)),
              "expected_status" =>
                Schema.enum("Observed requirement-document status", ~w(draft formal))
            },
            ["document_id"]
          )
      ),
      Tool.new("document-list_annotations", &__MODULE__.list_annotations/2,
        title: "List a document's annotations",
        description:
          "Lists the notes people left on a document, one row each. A note that is `open` " <>
            "is somebody saying this text is wrong and nobody has settled it yet. Read one " <>
            "in full with `document-get_annotation`: this list carries no replies.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "block_id" => Schema.string("Only notes on this block, or \"none\" for unanchored"),
              "confirmed" =>
                Schema.boolean("true for settled notes, false for still-open ones", nil)
            },
            ["document_id"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("document-get_annotation", &__MODULE__.get_annotation/2,
        title: "Show one annotation",
        description:
          "Shows one note and everything written under it. The replies are the point: what " <>
            "was decided about an objection is further down the thread.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "annotation_id" => Schema.uuid("The annotation's id")
            },
            ["document_id", "annotation_id"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("document-create_annotation", &__MODULE__.annotate_document/2,
        title: "Open a note on a document",
        description:
          "Open a discussion on a published revision or on an individual proposal. " <>
            "Use revision_id for a whole document or block; proposal_id pins one diff atomically. " <>
            "Every D2 selection must include the exact quote; separate cross-block selections into individual notes.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "body" => Schema.string("The note"),
              "revision_id" => Schema.uuid("Published revision you read; omit for a proposal"),
              "block_id" => Schema.uuid("Optional block in the named revision"),
              "proposal_id" =>
                Schema.uuid("Individual diff to pin and discuss, instead of revision_id"),
              "side" => Schema.enum("Optional side of a diff", ~w(before after)),
              "selection" =>
                Schema.object(
                  %{
                    "start" => Schema.integer("Inclusive UTF-8 byte offset", minimum: 0),
                    "end" => Schema.integer("Exclusive UTF-8 byte offset", minimum: 1),
                    "quote" =>
                      Schema.string("Exact text at the named range; required for D2 selections")
                  },
                  ~w(start end)
                )
            },
            ["document_id", "body"]
          )
      ),
      Tool.new("document-reply_annotation", &__MODULE__.reply_annotation/2,
        title: "Reply to a note",
        description: "Writes a follow-up under a note as the caller.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "annotation_id" => Schema.uuid("The note being answered"),
              "body" => Schema.string("The reply")
            },
            ["document_id", "annotation_id", "body"]
          )
      ),
      Tool.new("document-list_backlinks", &__MODULE__.list_backlinks/2,
        title: "Show what points at a document",
        description:
          "Lists everything whose text cites this document, grouped by where the text " <>
            "lives. Read this before rewriting a decision that is cited elsewhere: the " <>
            "other end will still be saying the old thing.",
        input_schema: Schema.object(%{"document_id" => @document_id}, ["document_id"]),
        annotations: Tool.read_only()
      )
    ] ++ DocumentEditTools.tools() ++ DocumentLabelTools.tools() ++ DocumentCatalogTools.tools()
  end

  @doc false
  def list(args, ctx) do
    Reply.run(fn -> do_list(args, ctx) end)
  end

  defp do_list(args, ctx) do
    with {:ok, filter} <- DocumentFilter.parse(args),
         {:ok, label_filter} <- LabelFilterParams.parse_mcp(args),
         {:ok, scope} <- Scope.parse(args),
         :ok <- check_list_label_auth(ctx, label_filter),
         documents =
           filter
           |> Map.merge(label_filter)
           |> Map.merge(scope)
           |> then(&documents().list_documents(&1)),
         :ok <- check_list_label_auth(ctx, label_filter) do
      %{"data" => rows} = Reply.as_json(DocumentJSON.index(%{documents: documents}))
      {:ok, %{documents: Enum.map(rows, &list_row/1)}}
    end
  end

  defp check_list_label_auth(_ctx, label_filter) when map_size(label_filter) == 0, do: :ok

  defp check_list_label_auth(%{auth: %{actor_id: _, credential_id: _}, server: _} = ctx, _filter) do
    caller = Caller.document_caller(ctx)

    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, "tool:document-list"),
         :ok <- Authority.need(auth, "tool:document-get_labels") do
      if OwnerPolicy.document_readable?(auth, :native), do: :ok, else: {:error, :forbidden}
    end
  end

  defp check_list_label_auth(_ctx, _filter), do: {:error, :forbidden}

  @doc false
  def create_document(%{"scope" => "native", "body" => body} = args, ctx) do
    attrs = Map.put(args, "markdown", body)

    Reply.run(fn ->
      with :ok <- category_grant(args, ctx), do: create_native(attrs, ctx)
    end)
  end

  def create_document(%{"body" => body} = args, ctx) do
    cond do
      String.trim(body) == "" ->
        Reply.input_error("body has no content to write")

      Map.get(args, "dry_run", false) ->
        Reply.run(fn -> dry_run(args["title"], body) end)

      true ->
        Reply.run(fn -> create_requirement(args, ctx) end)
    end
  end

  defp create_requirement(%{"requirement_id" => id} = args, ctx) when is_binary(id) do
    if Map.get(args, "scope", "requirement") == "requirement",
      do: create(args, ctx),
      else: {:error, :validation_error, %{scope: ["must be native or requirement"]}}
  end

  defp create_requirement(_args, _ctx),
    do: {:error, :intent_required, %{missing: ["scope or explicit requirement_id"]}}

  defp category_grant(%{"category_id" => id}, ctx) when not is_nil(id) do
    if Capabilities.tool_available?(ctx, "document-set_category"),
      do: :ok,
      else: {:error, :forbidden, %{}}
  end

  defp category_grant(_args, _ctx), do: :ok

  defp create_native(%{"dry_run" => true} = attrs, _ctx), do: NativeDocuments.preview(attrs)

  defp create_native(attrs, ctx) do
    with {:ok, document} <- NativeDocuments.create(Caller.actor(ctx), attrs) do
      {:ok, Reply.as_json(DocumentJSON.show(%{document: document}))}
    end
  end

  defp create(args, ctx) do
    with {:ok, document} <- documents().create_document(document_attrs(args, attribution(ctx))) do
      {:ok, "created draft document #{document.id}"}
    end
  end

  defp document_attrs(args, attribution) do
    attribution
    |> Map.put("title", args["title"])
    |> Map.put("markdown", args["body"])
    |> Map.merge(Map.take(args, ["kind", "requirement_id", "change_summary"]))
  end

  @doc false
  def classify_document(%{"document_id" => id} = args, ctx) do
    attrs =
      args
      |> Map.take(["kind", "requirement_id"])
      |> maybe_clear_requirement()

    if attrs == %{} do
      Reply.input_error("pass kind or requirement_id; content and revision history are unchanged")
    else
      Reply.run(fn -> classify(id, Map.merge(args, attrs), attrs, ctx) end)
    end
  end

  defp classify(id, request, attrs, ctx) do
    document = documents().get_document!(id)

    with {:ok, _document} <- change_classification(document, request, attrs, ctx) do
      {:ok, "updated document metadata #{id}"}
    end
  end

  # The existing MCP classification grant does not admit D2 independent
  # documents into requirements. That transition remains the human REST flow.
  defp change_classification(%{content_format: :blocks_v2, requirement_id: nil}, _, _, _),
    do: {:error, :forbidden, %{}}

  defp change_classification(document, %{"requirement_id" => _} = request, _attrs, ctx),
    do: ScopeTransfer.perform(document.id, Caller.actor(ctx), request)

  defp change_classification(%{requirement_id: id} = document, request, _attrs, ctx)
       when not is_nil(id),
       do: ScopeTransfer.perform(document.id, Caller.actor(ctx), request)

  defp change_classification(document, _request, attrs, _ctx),
    do: documents().update_document_metadata(document, attrs)

  @doc false
  def list_annotations(%{"document_id" => id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, filter} <- AnnotationFilter.parse(Params.stringify(args)) do
        document = documents().get_document!(id)
        annotations = annotations_module().list_annotations(document, filter)

        %{"data" => rows} =
          Reply.as_json(AnnotationJSON.index(%{annotations: annotations}))

        {:ok, %{annotations: rows}}
      end
    end)
  end

  @doc false
  def get_annotation(%{"document_id" => id, "annotation_id" => annotation_id}, _ctx) do
    Reply.run(fn ->
      document = documents().get_document!(id)
      annotation = annotations_module().get_annotation!(document, annotation_id)
      %{"data" => data} = Reply.as_json(AnnotationJSON.show(%{annotation: annotation}))

      {:ok, data}
    end)
  end

  @doc false
  def annotate_document(%{"body" => body} = args, ctx) do
    if String.trim(body) == "" do
      Reply.input_error("body has no content to write")
    else
      Reply.run(fn -> annotate(args, ctx) end)
    end
  end

  defp annotate(args, ctx) do
    with {:ok, annotation} <- create_annotation(args, attribution(ctx)) do
      if still_authorized?(ctx, "tool:document-create_annotation"),
        do: {:ok, annotate_report(annotation, Map.has_key?(args, "block_id"))},
        else: {:ok, %{result: "committed"}}
    end
  end

  defp create_annotation(args, attribution) do
    document = documents().get_document!(args["document_id"])

    attrs =
      attribution
      |> Map.merge(Map.take(args, ~w(block_id revision_id proposal_id side selection)))
      |> Map.put("content", args["body"])

    annotations_module().create_annotation(document, attrs)
  end

  @doc false
  def reply_annotation(%{"annotation_id" => annotation_id, "body" => body} = args, ctx) do
    if String.trim(body) == "" do
      Reply.input_error("body has no content to write")
    else
      Reply.run(fn -> reply(args, ctx, annotation_id) end)
    end
  end

  defp reply(args, ctx, annotation_id) do
    with {:ok, reply} <- create_reply(args, attribution(ctx)) do
      if still_authorized?(ctx, "tool:document-reply_annotation"),
        do: {:ok, "replied to #{annotation_id}  #{reply.id}"},
        else: {:ok, %{result: "committed"}}
    end
  end

  defp still_authorized?(%{auth: %{credential_id: _}} = ctx, action) do
    caller = Caller.requirement_caller(ctx)

    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, action) do
      true
    else
      _ -> false
    end
  end

  defp still_authorized?(_ctx, _action), do: true

  defp create_reply(args, attribution) do
    document = documents().get_document!(args["document_id"])
    annotation = annotations_module().get_annotation!(document, args["annotation_id"])

    annotations_module().create_reply(annotation, Map.put(attribution, "content", args["body"]))
  end

  @doc false
  def list_backlinks(%{"document_id" => id}, _ctx) do
    Reply.run(fn ->
      case References.parse("rinto://document/#{id}") do
        {:ok, reference} ->
          backlinks = Utils.module(:links).backlinks(reference)
          %{"data" => data} = Reply.as_json(BacklinkJSON.index(%{backlinks: backlinks}))
          {:ok, data}

        :error ->
          Reply.input_error("document_id is not an id: #{id}")
      end
    end)
  end

  defp list_row(document) do
    %{
      "id" => document["id"],
      "title" => get_in(document, ["latest_revision", "title"]),
      "kind" => document["kind"],
      "status" => document["status"],
      "requirement_id" => document["requirement_id"],
      "updated_at" => document["updated_at"]
    }
  end

  defp attribution(ctx), do: %{"actor_id" => Caller.actor(ctx).id}

  defp dry_run(title, body) do
    case documents().preview_blocks(body) do
      {:ok, contents} ->
        lines =
          contents
          |> Enum.with_index(1)
          |> Enum.map_join("\n", fn {content, index} ->
            opening = content |> String.split("\n", trim: true) |> List.first("") |> String.trim()

            "  #{String.pad_leading(to_string(index), 2)}. #{opening}  (#{String.length(content)} chars)"
          end)

        {:ok, "title: #{title}\n#{length(contents)} block(s), nothing created:\n" <> lines}

      {:error, :unresolvable_references, _details} = error ->
        error

      {:error, _reason} ->
        Reply.input_error("body is not valid markdown")
    end
  end

  defp maybe_clear_requirement(attrs) do
    case Map.get(attrs, "requirement_id") do
      "none" -> Map.put(attrs, "requirement_id", nil)
      _present_or_absent -> attrs
    end
  end

  defp annotate_report(annotation, anchored?) do
    case annotation.block_id do
      nil when anchored? ->
        "#{annotation.id}  unanchored -- the block you named is not in this document"

      nil ->
        "#{annotation.id}  about the document as a whole"

      block_id ->
        "#{annotation.id}  anchored to block #{block_id}"
    end
  end

  defp documents, do: Utils.module(:documents)
  defp annotations_module, do: Utils.module(:annotations)
end
