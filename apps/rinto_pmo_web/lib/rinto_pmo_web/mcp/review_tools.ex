defmodule RintoPMOWeb.MCP.ReviewTools do
  @moduledoc "Cross-session review notes, directly editable without a topic or Pi."

  alias RintoPMO.Projects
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
        "Find reviews by project, title or description. Archived reviews are listed only when archived=true.",
        %{
          "project_slug" => Schema.string("Optional project scope"),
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
        "Create a project-scoped review collection. No agent is started and no document types or workflow are imposed.",
        %{
          "project_slug" => Schema.string("Owning project's slug"),
          "title" => Schema.string("Review title"),
          "description" =>
            Schema.string("Short description to help later sessions find the review")
        },
        ["project_slug", "title"]
      ),
      tool(
        "review_update",
        &__MODULE__.review_update/2,
        "Directly update the review title or description. Its project cannot change.",
        Map.merge(review, %{
          "title" => Schema.string("New title"),
          "description" => Schema.string("New description; empty clears it")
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

  defp create(%{"project_slug" => ""}),
    do: {:error, :bad_request, %{project_slug: ["is required"]}}

  defp create(%{"project_slug" => slug} = args) do
    with {:ok, review} <- Reviews.create_review(Projects.get_project_by_slug!(slug), args) do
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
