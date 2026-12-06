defmodule RintoPMOWeb.MCP.DocumentTools do
  @moduledoc """
  Reading a document, proposing a change to it, and everything written about
  it.

  A document's text is answered as markdown; Markdown escaped into
  a JSON string is harder for a model to read than the markdown itself. The
  comment lines carry what a follow-up call needs -- above all
  `base_revision_id`, which a proposal has to name. Everything that is data
  rather than prose -- lists, proposals, annotations, backlinks -- is JSON.

  Proposals name a base revision and are independently reviewed.
  """

  alias RintoPMO.Documents.BlockProposal
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.Scope
  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.References
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.DocumentEditTools
  alias RintoPMOWeb.MCP.Params
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.AnnotationFilter
  alias RintoPMOWeb.V1.AnnotationJSON
  alias RintoPMOWeb.V1.BacklinkJSON
  alias RintoPMOWeb.V1.BlockProposalJSON
  alias RintoPMOWeb.V1.DocumentFilter
  alias RintoPMOWeb.V1.DocumentJSON
  alias RintoPMOWeb.V1.ProposalFilter

  @document_id %{"type" => "string", "description" => "The document's id"}

  @kinds Document.kinds() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
  @statuses Document.statuses() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
  @proposal_statuses BlockProposal.statuses() |> Enum.map(&Atom.to_string/1) |> Enum.sort()

  @doc false
  def register(server), do: Tool.register(server, tools())

  @doc false
  def tools do
    [
      Tool.new("doc_list", &__MODULE__.doc_list/2,
        title: "List documents",
        description:
          "Lists unarchived documents, pinned first and then newest first. Filters do not " <>
            "infer ownership: without `requirement_id`, only documents belonging to no " <>
            "requirement are listed, and `all` includes the rest. Absent status includes " <>
            "drafts.",
        input_schema:
          Schema.object(%{
            "project_id" =>
              Schema.string("A project id, or the word none for unassigned documents"),
            "status" => Schema.enum("Only this state", @statuses),
            "kind" => Schema.enum("Only this purpose", @kinds),
            "requirement_id" => Schema.string("A requirement id, or the words none and all")
          }),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_show", &__MODULE__.doc_show/2,
        title: "Show a document",
        description:
          "Prints committed Markdown and its base_revision_id. with_block_ids labels blocks for a proposal.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "with_block_ids" => Schema.boolean("Label each block with its id")
            },
            ["document_id"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_create", &__MODULE__.doc_create/2,
        title: "Create a document",
        description:
          "Creates a draft document from Markdown. `title` and `body` are supplied " <>
            "separately: the title is never read out of the body. The server splits the " <>
            "body into blocks at `#`, `##` and `###` headings. `dry_run: true` reports the " <>
            "split without creating anything.",
        input_schema:
          Schema.object(
            %{
              "title" => Schema.string("The document's title"),
              "body" => Schema.string("The document as Markdown"),
              "project_id" =>
                Schema.uuid("The project to file it under; default project if absent"),
              "kind" => Schema.enum("The document's purpose", @kinds),
              "requirement_id" => Schema.uuid("The requirement it belongs to"),
              "change_summary" => Schema.string("What this records, for the revision log"),
              "dry_run" => Schema.boolean("Report the block split without creating anything")
            },
            ["title", "body"]
          )
      ),
      Tool.new("doc_classify", &__MODULE__.doc_classify/2,
        title: "Classify a document",
        description:
          "Changes a document's purpose or owning requirement without revising its " <>
            "content. Pass at least one of `kind` and `requirement_id`; " <>
            "`requirement_id: \"none\"` removes the association.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "kind" => Schema.enum("The document's purpose", @kinds),
              "requirement_id" => Schema.string("A requirement id, or \"none\"")
            },
            ["document_id"]
          )
      ),
      Tool.new("doc_propose", &__MODULE__.doc_propose/2,
        title: "Propose a document change",
        description:
          "Puts a change up for a person to review; it changes nothing until they publish " <>
            "it. The proposing actor must be an enabled Multica agent. " <>
            "Pass exactly one of: `body` alone to rewrite the whole document, `body` with " <>
            "`block_id` to change one block, or `title` to rename it. `base_revision_id` is " <>
            "the one `doc_show` printed for the text you read. Each submission creates independent review candidates.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "base_revision_id" => Schema.uuid("The revision the text was read from"),
              "agent_id" =>
                Schema.uuid("Optional legacy input; must match the credential's agent"),
              "body" => Schema.string("Markdown: the whole document, or one block"),
              "block_id" => Schema.uuid("Change only this block"),
              "title" => Schema.string("Propose this as the document's title"),
              "change_summary" => Schema.string("What this change does, shown to the reviewer")
            },
            ["document_id", "base_revision_id"]
          )
      ),
      Tool.new("doc_proposals", &__MODULE__.doc_proposals/2,
        title: "List a document's proposals",
        description:
          "Lists the changes standing on a document, with the state each still has against " <>
            "the current document revision.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "status" => Schema.enum("Only proposals in this state", @proposal_statuses),
              "block_id" => Schema.uuid("Only proposals on this block")
            },
            ["document_id"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_proposal", &__MODULE__.doc_proposal/2,
        title: "Show one proposal",
        description:
          "Shows one standing change, including the text it wants and the proposals it " <>
            "conflicts with.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "proposal_id" => Schema.uuid("The proposal's id")
            },
            ["document_id", "proposal_id"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_contentions", &__MODULE__.doc_contentions/2,
        title: "Show a document's contentions",
        description:
          "Lists pairs of live proposals that claim the same thing and cannot both stand, " <>
            "with the reason and the block they are about.",
        input_schema: Schema.object(%{"document_id" => @document_id}, ["document_id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_annotations", &__MODULE__.doc_annotations/2,
        title: "List a document's annotations",
        description:
          "Lists the notes people left on a document, one row each. A note that is `open` " <>
            "is somebody saying this text is wrong and nobody has settled it yet. Read one " <>
            "in full with `doc_annotation`: this list carries no replies.",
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
      Tool.new("doc_annotation", &__MODULE__.doc_annotation/2,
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
      Tool.new("doc_annotate", &__MODULE__.doc_annotate/2,
        title: "Open a note on a document",
        description:
          "Writes a note on a document, optionally pinned to a block. A `block_id` that is " <>
            "not in the document leaves the note unanchored rather than refusing it; the " <>
            "answer says where it landed.",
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
                    "end" => Schema.integer("Exclusive UTF-8 byte offset", minimum: 1)
                  },
                  ~w(start end)
                )
            },
            ["document_id", "body"]
          )
      ),
      Tool.new("doc_annotation_reply", &__MODULE__.doc_annotation_reply/2,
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
      Tool.new("doc_backlinks", &__MODULE__.doc_backlinks/2,
        title: "Show what points at a document",
        description:
          "Lists everything whose text cites this document, grouped by where the text " <>
            "lives. Read this before rewriting a decision that is cited elsewhere: the " <>
            "other end will still be saying the old thing.",
        input_schema: Schema.object(%{"document_id" => @document_id}, ["document_id"]),
        annotations: Tool.read_only()
      )
    ] ++ DocumentEditTools.tools()
  end

  @doc false
  def doc_list(args, _ctx) do
    Reply.run(fn ->
      with {:ok, filter} <- DocumentFilter.parse(args),
           {:ok, scope} <- Scope.parse(args) do
        documents = documents().list_documents(Map.merge(filter, scope))
        %{"data" => rows} = Reply.as_json(DocumentJSON.index(%{documents: documents}))

        {:ok, %{documents: Enum.map(rows, &list_row/1)}}
      end
    end)
  end

  @doc false
  def doc_show(%{"document_id" => id} = args, _ctx) do
    committed(id, Map.get(args, "with_block_ids", false))
  end

  @doc false
  def doc_create(%{"body" => body} = args, ctx) do
    cond do
      String.trim(body) == "" ->
        Reply.input_error("body has no content to write")

      Map.get(args, "dry_run", false) ->
        Reply.run(fn -> dry_run(args["title"], body) end)

      true ->
        Reply.run(fn -> create(args, ctx) end)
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
    |> Map.merge(Map.take(args, ["project_id", "kind", "requirement_id", "change_summary"]))
  end

  @doc false
  def doc_classify(%{"document_id" => id} = args, _ctx) do
    attrs =
      args
      |> Map.take(["kind", "requirement_id"])
      |> maybe_clear_requirement()

    if attrs == %{} do
      Reply.input_error("pass kind or requirement_id; content and revision history are unchanged")
    else
      Reply.run(fn -> classify(id, attrs) end)
    end
  end

  defp classify(id, attrs) do
    document = documents().get_document!(id)

    with {:ok, _document} <- documents().update_document_metadata(document, attrs) do
      {:ok, "updated document metadata #{id}"}
    end
  end

  @doc false
  def doc_propose(%{"document_id" => id} = args, ctx) do
    actor_id = Caller.actor(ctx).id

    with {:ok, kind} <- kind(args),
         :ok <- check_agent_id(args, actor_id) do
      Reply.run(fn -> submit(id, kind, proposal_attrs(args, actor_id)) end)
    end
  end

  defp check_agent_id(args, actor_id) do
    if Map.get(args, "agent_id", actor_id) == actor_id,
      do: :ok,
      else: Reply.input_error("agent_id must match the credential's agent")
  end

  defp proposal_attrs(args, actor_id) do
    %{
      "agent_id" => actor_id,
      "change_summary" => Map.get(args, "change_summary"),
      "content" => Map.get(args, "title") || Map.get(args, "body"),
      "base_revision_id" => Map.get(args, "base_revision_id"),
      "block_id" => Map.get(args, "block_id")
    }
  end

  @doc false
  def doc_proposals(%{"document_id" => id} = args, _ctx) do
    Reply.run(fn -> proposals(id, args) end)
  end

  defp proposals(id, args) do
    with {:ok, filter} <-
           ProposalFilter.parse(Params.stringify(Map.take(args, ["status", "block_id"]))),
         {:ok, review} <- review(id, filter) do
      %{"data" => rows, "meta" => meta} =
        Reply.as_json(BlockProposalJSON.index(%{review: review}))

      {:ok,
       %{
         proposals: Enum.map(rows, &proposal_summary/1),
         current_revision_id: meta["current_revision_id"]
       }}
    end
  end

  defp review(id, filter) do
    document = documents().get_document!(id)
    documents().review_proposals(document, filter)
  end

  @doc false
  def doc_proposal(%{"document_id" => id, "proposal_id" => proposal_id}, _ctx) do
    Reply.run(fn ->
      with {:ok, proposal_id} <- cast_uuid(proposal_id, "proposal_id") do
        review_proposal(id, proposal_id)
      end
    end)
  end

  defp review_proposal(id, proposal_id) do
    document = documents().get_document!(id)

    with {:ok, review} <- documents().review_proposals(document, %{id: proposal_id}) do
      case review.proposals do
        [detail] ->
          %{"data" => data} = Reply.as_json(BlockProposalJSON.show(%{detail: detail}))
          {:ok, data}

        [] when document.status == :draft ->
          {:error, :not_found, %{proposal_id: proposal_id}}

        [] ->
          WorkingCopies.show(document, proposal_id)
      end
    end
  end

  @doc false
  def doc_contentions(%{"document_id" => id}, _ctx) do
    Reply.run(fn ->
      document = documents().get_document!(id)

      %{"data" => contentions} =
        Reply.as_json(
          BlockProposalJSON.contentions(%{contentions: documents().contentions(document)})
        )

      {:ok, %{contentions: contentions}}
    end)
  end

  @doc false
  def doc_annotations(%{"document_id" => id} = args, _ctx) do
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
  def doc_annotation(%{"document_id" => id, "annotation_id" => annotation_id}, _ctx) do
    Reply.run(fn ->
      document = documents().get_document!(id)
      annotation = annotations_module().get_annotation!(document, annotation_id)
      %{"data" => data} = Reply.as_json(AnnotationJSON.show(%{annotation: annotation}))

      {:ok, data}
    end)
  end

  @doc false
  def doc_annotate(%{"body" => body} = args, ctx) do
    if String.trim(body) == "" do
      Reply.input_error("body has no content to write")
    else
      Reply.run(fn -> annotate(args, ctx) end)
    end
  end

  defp annotate(args, ctx) do
    with {:ok, annotation} <- create_annotation(args, attribution(ctx)) do
      {:ok, annotate_report(annotation, Map.has_key?(args, "block_id"))}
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
  def doc_annotation_reply(%{"annotation_id" => annotation_id, "body" => body} = args, ctx) do
    if String.trim(body) == "" do
      Reply.input_error("body has no content to write")
    else
      Reply.run(fn -> reply(args, ctx, annotation_id) end)
    end
  end

  defp reply(args, ctx, annotation_id) do
    with {:ok, reply} <- create_reply(args, attribution(ctx)) do
      {:ok, "replied to #{annotation_id}  #{reply.id}"}
    end
  end

  defp create_reply(args, attribution) do
    document = documents().get_document!(args["document_id"])
    annotation = annotations_module().get_annotation!(document, args["annotation_id"])

    annotations_module().create_reply(annotation, Map.put(attribution, "content", args["body"]))
  end

  @doc false
  def doc_backlinks(%{"document_id" => id}, _ctx) do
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

  # A list, not the text: a document's worth of candidates would bury the ids,
  # and reading one is `doc_proposal`. The state is kept because whether a
  # proposal still applies is what decides whether it is worth opening.
  defp proposal_summary(proposal) do
    Map.take(proposal, ~w(
      id scope operation block_id status change_summary
      state adopted conflicting_proposal_ids
    ))
  end

  defp list_row(document) do
    %{
      "id" => document["id"],
      "title" => get_in(document, ["latest_revision", "title"]),
      "kind" => document["kind"],
      "status" => document["status"],
      "project_id" => document["project_id"],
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

  defp submit(id, kind, attrs) do
    with {:ok, proposed} <- propose(documents().get_document!(id), kind, attrs) do
      {:ok, report(Reply.as_json(BlockProposalJSON.proposed(%{proposed: proposed})))}
    end
  end

  defp committed(id, with_block_ids) do
    Reply.run(fn ->
      %{"data" => document} =
        Reply.as_json(DocumentJSON.show(%{document: documents().get_document!(id)}))

      revision = Map.fetch!(document, "latest_revision")

      header =
        [
          heading(revision["title"]),
          comment("project_id", document["project_id"]),
          comment("kind", document["kind"]),
          comment("requirement_id", document["requirement_id"]),
          comment("base_revision_id", revision["id"])
        ]

      blocks =
        Enum.map(revision["blocks"] || [], fn block ->
          block_label(block, with_block_ids) <> (block["content"] || "")
        end)

      {:ok, render(header, blocks, [])}
    end)
  end

  # Which of the three inputs this is. A whole-document
  # input comes back as several proposals, because that is what a rewrite is.
  defp kind(args) do
    case {Map.has_key?(args, "title"), Map.has_key?(args, "body"), Map.has_key?(args, "block_id")} do
      {true, false, false} ->
        {:ok, :title}

      {false, true, true} ->
        {:ok, :block}

      {false, true, false} ->
        {:ok, :document}

      _nothing_to_propose ->
        Reply.input_error(
          "nothing to propose: pass body to rewrite the document, body with block_id to " <>
            "change one block, or title to rename it"
        )
    end
  end

  defp maybe_clear_requirement(attrs) do
    case Map.get(attrs, "requirement_id") do
      "none" -> Map.put(attrs, "requirement_id", nil)
      _present_or_absent -> attrs
    end
  end

  defp cast_uuid(value, field) do
    case UUIDv7.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end

  defp propose(document, :document, attrs),
    do: documents().propose_document(document, Map.delete(attrs, "block_id"))

  defp propose(document, :title, attrs),
    do: documents().propose_title(document, Map.delete(attrs, "block_id"))

  defp propose(document, :block, attrs), do: documents().propose_block(document, attrs)

  # What the server made of it, one line per proposal so each can be named.
  defp report(answer) do
    [
      Enum.map(answer["data"] || [], &proposal_line/1),
      summary_lines(answer["summary"]),
      superseded_lines(answer["superseded"] || []),
      Enum.map(answer["contended"] || [], &contention_line/1)
    ]
    |> Enum.concat()
    |> Enum.join("\n")
  end

  defp proposal_line(proposal) do
    "proposed #{field(proposal, "scope")} #{field(proposal, "operation")} " <>
      "#{field(proposal, "id")}, awaiting review"
  end

  defp summary_lines(nil), do: []

  defp summary_lines(summary) do
    [
      "  #{field(summary, "changed", 0)} changed, #{field(summary, "added", 0)} added, " <>
        "#{field(summary, "removed", 0)} removed, #{field(summary, "moved", 0)} moved"
    ]
  end

  defp superseded_lines([]), do: []

  defp superseded_lines(ids),
    do: ["  this replaced #{length(ids)} earlier change(s) of yours: #{Enum.join(ids, ", ")}"]

  defp contention_line(entry) do
    "  #{field(entry, "proposal_id")} claims the same thing as " <>
      "#{Enum.join(field(entry, "conflicting_proposal_ids", ["?"]), ", ")}; " <>
      "a person chooses between them"
  end

  defp field(map, key, default \\ "?"), do: Map.get(map, key) || default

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

  defp block_label(block, true), do: "[#{block["block_id"] || "(no id)"}]\n"
  defp block_label(_block, false), do: ""

  defp heading(nil), do: nil
  defp heading(title), do: "# #{title}"

  # Comment lines rather than fields: everything else here is the document's
  # text, and a bare `project_id: ...` line would read as part of it.
  defp comment(_field, nil), do: nil
  defp comment(field, value), do: "<!-- #{field}: #{value} -->"

  defp render(header, blocks, warnings) do
    [Enum.reject(header, &is_nil/1), [Enum.join(blocks, "\n\n")], warnings]
    |> Enum.concat()
    |> Enum.join("\n\n")
  end

  defp documents, do: Utils.module(:documents)
  defp annotations_module, do: Utils.module(:annotations)
end
