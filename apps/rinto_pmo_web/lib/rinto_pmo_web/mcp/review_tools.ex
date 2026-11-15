defmodule RintoPMOWeb.MCP.ReviewTools do
  @moduledoc "Human-directed review notes, independent of projects, topics and Pi."

  alias RintoPMO.Reviews
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.ReviewFilter
  alias RintoPMOWeb.V1.ReviewJSON

  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  def tools do
    review = %{"review_id" => Schema.uuid("The review's id")}
    document = Map.put(review, "document_id", Schema.uuid("A document owned by this review"))

    content = %{
      "title" => Schema.string("Document title"),
      "markdown" => Schema.string("Free-form Markdown; empty content is allowed")
    }

    [
      tool(
        "review_list",
        &__MODULE__.review_list/2,
        "Find independent reviews by title, description or completion status. Each result includes meta for selecting the relevant review across sessions. Defaults to open; use status=completed for finished reviews or status=all for both statuses. Archived reviews are listed only when archived=true.",
        %{
          "status" =>
            Schema.enum(
              "Completion status filter; defaults to open; all includes both statuses",
              [
                "open",
                "completed",
                "all"
              ]
            )
            |> Map.put("default", "open"),
          "q" => Schema.string("Text to find in title or description"),
          "archived" => Schema.boolean("List archived reviews instead")
        },
        [],
        true
      ),
      tool(
        "review_show",
        &__MODULE__.review_show/2,
        "Read a review and its document directory. Read individual documents as needed to resume work across sessions.",
        review,
        ["review_id"],
        true
      ),
      tool(
        "review_create",
        &__MODULE__.review_create/2,
        "Create an independent review for user-directed review work. Starts open by default; no project or agent is required.",
        %{
          "title" => Schema.string("Review title"),
          "status" => Schema.enum("Completion status; defaults to open", ["open", "completed"]),
          "meta" => %{
            "description" =>
              "Any JSON value with context for selecting this review in later sessions, such as repository, branch or purpose. Defaults to an empty object.",
            "default" => %{}
          },
          "description" =>
            Schema.string("Short description to help later sessions find the review")
        },
        ["title"]
      ),
      tool(
        "review_update",
        &__MODULE__.review_update/2,
        "Update the review title, description, completion status or meta at the user's direction. Set status to completed to finish or open to reopen. Completion permits editing; archiving is separate.",
        Map.merge(review, %{
          "title" => Schema.string("New title"),
          "description" => Schema.string("New description; empty clears it"),
          "status" => Schema.enum("New completion status", ["open", "completed"]),
          "meta" => %{
            "description" =>
              "Replace the entire meta JSON value; omitted preserves it, null clears it. Read and retain any existing keys you still need. Returned by review_list for selection across sessions."
          }
        }),
        ["review_id"]
      ),
      tool(
        "review_archive",
        &__MODULE__.review_archive/2,
        "Archive a review, preserving all documents and history. Archived reviews are readable but cannot be edited.",
        review,
        ["review_id"]
      ),
      tool(
        "review_restore",
        &__MODULE__.review_restore/2,
        "Restore an archived review so its documents can be edited again.",
        review,
        ["review_id"]
      ),
      tool(
        "review_document_list",
        &__MODULE__.review_document_list/2,
        "List a review's document directory. Optional q searches titles and Markdown literally; results omit bodies.",
        Map.put(review, "q", Schema.string("Optional text to find in titles or Markdown")),
        ["review_id"],
        true
      ),
      tool(
        "review_document_show",
        &__MODULE__.review_document_show/2,
        "Read the current Markdown and version. Use this version as base_version when updating.",
        document,
        ["review_id", "document_id"],
        true
      ),
      tool(
        "review_document_create",
        &__MODULE__.review_document_create/2,
        "Save a Markdown document directly inside one review. It is immediately readable, never enters the ordinary document library, and requires no proposal, adoption, topic or Pi.",
        Map.merge(review, content),
        ["review_id", "title"]
      ),
      tool(
        "review_document_update",
        &__MODULE__.review_document_update/2,
        "Directly replace title and/or Markdown and retain history. Requires the version read. On stale_review_document, reread and reconcile; never blindly overwrite. Empty Markdown clears the body. To restore history, save that snapshot against the current version.",
        document
        |> Map.merge(content)
        |> Map.put(
          "base_version",
          Schema.integer("The current version read before editing", minimum: 1)
        ),
        ["review_id", "document_id", "base_version"]
      ),
      tool(
        "review_document_revisions",
        &__MODULE__.review_document_revisions/2,
        "List saved versions, newest first, without bodies. These are history snapshots, not pending proposals.",
        document,
        ["review_id", "document_id"],
        true
      ),
      tool(
        "review_document_revision",
        &__MODULE__.review_document_revision/2,
        "Read a specific historical Markdown snapshot belonging to this review document.",
        Map.put(document, "revision_id", Schema.uuid("The revision's id")),
        ["review_id", "document_id", "revision_id"],
        true
      )
    ]
  end

  def review_list(args, _ctx) do
    args =
      Map.update(args, "status", "open", fn
        "all" -> nil
        status -> status
      end)

    Reply.run(fn ->
      with {:ok, filters} <- ReviewFilter.parse(args) do
        %{reviews: Enum.map(Reviews.list_reviews(filters), &ReviewJSON.summary/1)}
        |> Reply.as_json()
      end
    end)
  end

  def review_show(%{"review_id" => id}, _ctx), do: Reply.run(fn -> detail(id) end)

  def review_create(args, _ctx), do: Reply.run(fn -> create(args) end)

  def review_update(%{"review_id" => id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, review} <- Reviews.update_review(id, args), do: detail(review.id)
    end)
  end

  def review_archive(%{"review_id" => id}, _ctx), do: archive(id, true)
  def review_restore(%{"review_id" => id}, _ctx), do: archive(id, false)

  def review_document_list(%{"review_id" => id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, q} <- ReviewFilter.query(args) do
        %{documents: Enum.map(Reviews.list_documents(id, q), &ReviewJSON.document_summary/1)}
        |> Reply.as_json()
      end
    end)
  end

  def review_document_show(%{"review_id" => id, "document_id" => document_id}, _ctx) do
    Reply.run(fn ->
      Reviews.get_document!(id, document_id) |> ReviewJSON.document() |> Reply.as_json()
    end)
  end

  def review_document_create(%{"review_id" => id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, document} <- Reviews.create_document(id, args),
           do: document |> ReviewJSON.document() |> Reply.as_json()
    end)
  end

  def review_document_update(%{"review_id" => id, "document_id" => document_id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, document} <- Reviews.update_document(id, document_id, args),
           do: document |> ReviewJSON.document() |> Reply.as_json()
    end)
  end

  def review_document_revisions(%{"review_id" => id, "document_id" => document_id}, _ctx) do
    Reply.run(fn ->
      %{
        revisions:
          Enum.map(Reviews.list_revisions(id, document_id), &ReviewJSON.revision_summary/1)
      }
      |> Reply.as_json()
    end)
  end

  def review_document_revision(
        %{"review_id" => id, "document_id" => document_id, "revision_id" => revision_id},
        _ctx
      ) do
    Reply.run(fn ->
      Reviews.get_revision!(id, document_id, revision_id)
      |> ReviewJSON.revision()
      |> Reply.as_json()
    end)
  end

  defp archive(id, archived) do
    Reply.run(fn ->
      with {:ok, review} <- Reviews.set_archived(id, archived), do: detail(review.id)
    end)
  end

  defp create(args) do
    with {:ok, review} <- Reviews.create_review(args) do
      detail(review.id)
    end
  end

  defp detail(id) do
    %{data: review} =
      ReviewJSON.show(%{review: Reviews.get_review!(id), documents: Reviews.list_documents(id)})

    Reply.as_json(review)
  end

  defp tool(name, handler, description, properties, required, read_only \\ false) do
    opts = [description: description, input_schema: Schema.object(properties, required)]
    opts = if read_only, do: Keyword.put(opts, :annotations, Tool.read_only()), else: opts
    Tool.new(name, handler, opts)
  end
end
