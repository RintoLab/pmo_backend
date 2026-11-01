defmodule RintoPMOWeb.MCP.DocumentTools do
  @moduledoc """
  Reading a document and proposing a change to it.

  Answers are text, laid out as `rinto-pmo doc show` and `doc propose` print
  them: a document is markdown, and markdown escaped into a JSON string is
  harder for a model to read than the markdown itself. The comment lines carry
  what a follow-up call needs -- above all `base_revision_id`, which a proposal
  has to name.

  Proposals belong to a topic, so `doc_propose` and the working view need the
  caller to be in one (`RintoPMOWeb.MCP.Caller`). Outside a topic there are no
  proposals, only revisions, and there is no tool for those here: committing is
  a person's act, as it is in the CLI.
  """

  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.V1.BlockProposalJSON
  alias RintoPMOWeb.V1.DocumentJSON

  @document_id %{"type" => "string", "description" => "The document's id"}

  @doc false
  def register(server) do
    server
    |> FastestMCP.add_tool("doc_show", &__MODULE__.doc_show/2,
      title: "Show a document",
      description:
        "Prints a document as markdown, with its `base_revision_id` and filing in comment " <>
          "lines. `working: true` reads it as the current topic sees it, with this topic's " <>
          "own standing proposals in place of the text they would replace -- read that " <>
          "before changing a document you already proposed changes to. " <>
          "`with_block_ids: true` labels each block, which `doc_propose` needs to change one.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "document_id" => @document_id,
          "working" => %{"type" => "boolean", "default" => false},
          "with_block_ids" => %{"type" => "boolean", "default" => false}
        },
        "required" => ["document_id"],
        "additionalProperties" => false
      },
      annotations: %{readOnlyHint: true, idempotentHint: true}
    )
    |> FastestMCP.add_tool("doc_propose", &__MODULE__.doc_propose/2,
      title: "Propose a document change",
      description:
        "Puts a change up for a person to review; it changes nothing until they publish " <>
          "it. Pass exactly one of: `body` alone to rewrite the whole document, `body` with " <>
          "`block_id` to change one block, or `title` to rename it. `base_revision_id` is " <>
          "the one `doc_show` printed for the text you read. Only inside a topic.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "document_id" => @document_id,
          "base_revision_id" => %{"type" => "string"},
          "body" => %{"type" => "string", "description" => "Markdown"},
          "block_id" => %{"type" => "string"},
          "title" => %{"type" => "string"},
          "change_summary" => %{"type" => "string"}
        },
        "required" => ["document_id", "base_revision_id"],
        "additionalProperties" => false
      }
    )
  end

  @doc false
  def doc_show(%{"document_id" => id} = args, ctx) do
    with_block_ids = Map.get(args, "with_block_ids", false)

    if Map.get(args, "working", false) do
      case Caller.conversation_id(ctx) do
        nil ->
          Reply.input_error(
            "a working copy belongs to a topic, and this is not running inside one; " <>
              "outside a topic there are no proposals, only revisions"
          )

        conversation_id ->
          working(id, conversation_id, with_block_ids)
      end
    else
      committed(id, with_block_ids)
    end
  end

  @doc false
  def doc_propose(%{"document_id" => id} = args, ctx) do
    with {:ok, conversation_id} <- topic(ctx),
         {:ok, kind} <- kind(args) do
      attrs = %{
        "conversation_id" => conversation_id,
        "change_summary" => Map.get(args, "change_summary"),
        "content" => Map.get(args, "title") || Map.get(args, "body"),
        "base_revision_id" => Map.get(args, "base_revision_id"),
        "block_id" => Map.get(args, "block_id")
      }

      Reply.run(fn -> submit(id, kind, attrs) end)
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

      with {:ok, conversation_id} <- cast_conversation_id(conversation_id),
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

  defp topic(ctx) do
    case Caller.conversation_id(ctx) do
      nil ->
        Reply.input_error(
          "a proposal belongs to a topic, and this is not running inside one; " <>
            "a change made outside a topic is a revision, not a proposal"
        )

      conversation_id ->
        {:ok, conversation_id}
    end
  end

  # The header is the caller's word, as the path segment is for
  # `GET /documents/:id/conversations/:conversation_id/blocks`, and is refused
  # the same way when it is not an id.
  defp cast_conversation_id(value) do
    case UUIDv7.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{"conversation_id" => ["is invalid"]}}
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
end
