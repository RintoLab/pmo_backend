defmodule RintoPMOWeb.MCP.DocumentTools do
  @moduledoc """
  Reading a document, proposing a change to it, and everything written about
  it.

  A document's text is answered as markdown, laid out as `rinto-pmo doc show`
  and `doc propose` print it: a document is markdown, and markdown escaped into
  a JSON string is harder for a model to read than the markdown itself. The
  comment lines carry what a follow-up call needs -- above all
  `base_revision_id`, which a proposal has to name. Everything that is data
  rather than prose -- lists, proposals, annotations, backlinks -- is JSON.

  Proposals belong to a topic, so `doc_propose` and the working view need the
  caller to name one (`RintoPMOWeb.MCP.Caller`). A document, a note and a reply
  may be written outside one; there the token's actor is the author, and inside
  one the work is signed as the topic's.
  """

  alias RintoPMO.Documents.BlockProposal
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.Scope
  alias RintoPMO.References
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Caller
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

  @topic_id %{
    "type" => "string",
    "description" =>
      "The topic this work belongs to. A connection already inside a topic may only repeat it."
  }

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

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
          "Prints a document as markdown, with its `base_revision_id` and filing in comment " <>
            "lines. `working: true` reads it as the named topic sees it, with this topic's " <>
            "own standing proposals in place of the text they would replace -- read that " <>
            "before changing a document you already proposed changes to. " <>
            "`with_block_ids: true` labels each block, which `doc_propose` needs to change one.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "topic_id" => @topic_id,
              "working" => Schema.boolean("Read the topic's working copy"),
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
            "split without creating anything. Inside a topic the document is signed as the " <>
            "topic's; outside, as the caller's.",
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
              "dry_run" => Schema.boolean("Report the block split without creating anything"),
              "topic_id" => @topic_id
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
            "it. Pass exactly one of: `body` alone to rewrite the whole document, `body` with " <>
            "`block_id` to change one block, or `title` to rename it. `base_revision_id` is " <>
            "the one `doc_show` printed for the text you read. A proposal belongs to a topic, " <>
            "so `topic_id` is required unless the connection is already in one.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "base_revision_id" => Schema.uuid("The revision the text was read from"),
              "body" => Schema.string("Markdown: the whole document, or one block"),
              "block_id" => Schema.uuid("Change only this block"),
              "title" => Schema.string("Propose this as the document's title"),
              "change_summary" => Schema.string("What this change does, shown to the reviewer"),
              "topic_id" => @topic_id
            },
            ["document_id", "base_revision_id"]
          )
      ),
      Tool.new("doc_proposals", &__MODULE__.doc_proposals/2,
        title: "List a document's proposals",
        description:
          "Lists the changes standing on a document, with the state each still has against " <>
            "the document as it now stands. `mine: true` limits the list to the named topic's " <>
            "own proposals, and needs a topic.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "mine" => Schema.boolean("Only the named topic's proposals"),
              "status" => Schema.enum("Only proposals in this state", @proposal_statuses),
              "block_id" => Schema.uuid("Only proposals on this block"),
              "topic_id" => @topic_id
            },
            ["document_id"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_proposal", &__MODULE__.doc_proposal/2,
        title: "Show one proposal",
        description:
          "Shows one standing change, including the text it wants and the proposals it " <>
            "conflicts with. This is how to read a competing topic's wording: " <>
            "`doc_show(working: true)` only counts other topics' proposals, it does not " <>
            "show them.",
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
            "answer says where it landed. Inside a topic the note is signed as the topic's; " <>
            "outside, as the caller's.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "body" => Schema.string("The note"),
              "block_id" => Schema.uuid("The block to pin it to"),
              "topic_id" => @topic_id
            },
            ["document_id", "body"]
          )
      ),
      Tool.new("doc_annotation_reply", &__MODULE__.doc_annotation_reply/2,
        title: "Reply to a note",
        description:
          "Writes a follow-up under a note. Inside a topic the reply is signed as the " <>
            "topic's; outside, as the caller's. One call, one reply.",
        input_schema:
          Schema.object(
            %{
              "document_id" => @document_id,
              "annotation_id" => Schema.uuid("The note being answered"),
              "body" => Schema.string("The reply"),
              "topic_id" => @topic_id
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
    ]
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
  def doc_show(%{"document_id" => id} = args, ctx) do
    with_block_ids = Map.get(args, "with_block_ids", false)

    if Map.get(args, "working", false) do
      working_document(args, ctx, with_block_ids)
    else
      committed(id, with_block_ids)
    end
  end

  defp working_document(args, ctx, with_block_ids) do
    with {:ok, topic_id} <- Caller.topic(ctx, args),
         {:ok, topic_id} <-
           require_topic(
             topic_id,
             "a working copy belongs to a topic, and this is not running inside one; " <>
               "outside a topic there are no proposals, only revisions"
           ) do
      working(args["document_id"], topic_id, with_block_ids)
    end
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
    with {:ok, attribution} <- attribution(ctx, args),
         {:ok, document} <- documents().create_document(document_attrs(args, attribution)) do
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
    with {:ok, topic_id} <- Caller.topic(ctx, args),
         {:ok, conversation_id} <-
           require_topic(
             topic_id,
             "a proposal belongs to a topic, and this is not running inside one; " <>
               "a change made outside a topic is a revision, not a proposal"
           ),
         {:ok, kind} <- kind(args) do
      Reply.run(fn -> submit(id, kind, proposal_attrs(conversation_id, args)) end)
    end
  end

  defp proposal_attrs(conversation_id, args) do
    %{
      "conversation_id" => conversation_id,
      "change_summary" => Map.get(args, "change_summary"),
      "content" => Map.get(args, "title") || Map.get(args, "body"),
      "base_revision_id" => Map.get(args, "base_revision_id"),
      "block_id" => Map.get(args, "block_id")
    }
  end

  @doc false
  def doc_proposals(%{"document_id" => id} = args, ctx) do
    Reply.run(fn -> proposals(id, args, ctx) end)
  end

  defp proposals(id, args, ctx) do
    with {:ok, filter} <- proposal_filter(args, ctx),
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
      with {:ok, proposal_id} <- cast_uuid(proposal_id, "proposal_id"),
           {:ok, detail} <- review_proposal(id, proposal_id) do
        %{"data" => data} = Reply.as_json(BlockProposalJSON.show(%{detail: detail}))
        {:ok, data}
      end
    end)
  end

  defp review_proposal(id, proposal_id) do
    document = documents().get_document!(id)

    with {:ok, review} <- documents().review_proposals(document, %{id: proposal_id}) do
      case review.proposals do
        [detail] -> {:ok, detail}
        [] -> Reply.error(:not_found, %{proposal_id: ["does not exist on this document"]})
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
    with {:ok, attribution} <- attribution(ctx, args),
         {:ok, annotation} <- create_annotation(args, attribution) do
      {:ok, annotate_report(annotation, Map.has_key?(args, "block_id"))}
    end
  end

  defp create_annotation(args, attribution) do
    document = documents().get_document!(args["document_id"])

    attrs =
      attribution
      |> Map.merge(Map.take(args, ["block_id"]))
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
    with {:ok, attribution} <- attribution(ctx, args),
         {:ok, reply} <- create_reply(args, attribution) do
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
      id scope operation block_id status change_summary conversation_id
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

  defp proposal_filter(args, ctx) do
    params = args |> Map.take(["status", "block_id"]) |> Params.stringify()

    case Map.get(args, "mine") do
      true -> mine_proposal_filter(args, ctx, params)
      _not_mine -> ProposalFilter.parse(params)
    end
  end

  defp mine_proposal_filter(args, ctx, params) do
    with {:ok, topic_id} <- Caller.topic(ctx, args),
         {:ok, conversation_id} <-
           require_topic(
             topic_id,
             "mine belongs to a topic, and this is not running inside one; " <>
               "pass topic_id or drop mine to read every topic's proposals"
           ),
         {:ok, conversation_id} <- cast_uuid(conversation_id, "topic_id") do
      ProposalFilter.parse(Map.put(params, "conversation_id", conversation_id))
    end
  end

  # Who is writing: the token's actor outside a topic, and inside one only the
  # topic -- the context derives the author from it, so passing both is how the
  # controller says the same thing.
  defp attribution(ctx, args) do
    with {:ok, topic_id} <- Caller.topic(ctx, args) do
      attribution_for(topic_id, Caller.actor(ctx).id)
    end
  end

  defp attribution_for(nil, actor_id), do: {:ok, %{"actor_id" => actor_id}}

  defp attribution_for(topic_id, actor_id) do
    with {:ok, topic_id} <- cast_uuid(topic_id, "topic_id") do
      {:ok, %{"actor_id" => actor_id, "conversation_id" => topic_id}}
    end
  end

  defp require_topic(nil, message), do: Reply.input_error(message)
  defp require_topic(topic_id, _message), do: {:ok, topic_id}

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

  defp working(id, conversation_id, with_block_ids) do
    Reply.run(fn ->
      context = documents()

      with {:ok, conversation_id} <- cast_uuid(conversation_id, "topic_id"),
           {:ok, view} <-
             context.conversation_document_view(context.get_document!(id), conversation_id) do
        {:ok, working_text(Reply.as_json(BlockProposalJSON.blocks(view)), with_block_ids)}
      end
    end)
  end

  defp working_text(answer, with_block_ids) do
    blocks =
      Enum.map(answer["data"] || [], fn block ->
        marks(block, with_block_ids) <> (block["content"] || "")
      end)

    # This topic's own changes that could not be laid over the document, named
    # rather than dropped: a topic told nothing about one proposes it again.
    warnings =
      Enum.map(answer["unapplicable"] || [], fn entry ->
        "! your proposal #{field(entry, "proposal_id")} cannot be applied to the " <>
          "document as it stands (#{field(entry, "reason", "unknown reason")})"
      end)

    render(
      [heading(answer["title"]), comment("base_revision_id", answer["revision_id"])],
      blocks,
      warnings
    )
  end

  # Which of the three inputs this is, as the CLI decides it. A whole-document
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

  # `proposed` says the text below is this topic's own change rather than the
  # committed text; `other_proposals` is a count and never the text, because
  # reconciling versions is a person's decision.
  defp marks(block, with_block_ids) do
    others =
      case block["other_proposals"] do
        count when is_integer(count) and count > 0 ->
          "! #{count} other topic(s) also want this block changed\n"

        _none ->
          ""
      end

    proposed =
      if block["proposed"] == true,
        do: "* your topic's proposal, not the committed text\n",
        else: ""

    block_label(block, with_block_ids) <> proposed <> others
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
