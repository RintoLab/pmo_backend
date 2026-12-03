defmodule RintoPMOWeb.MCP.WorksetTools do
  @moduledoc "Draft books (worksets) of temporary documents for human and agent collaboration."

  alias RintoPMO.Reviews
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.ReviewFilter
  alias RintoPMOWeb.V1.WorksetJSON

  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  def tools do
    workset = %{"workset_id" => Schema.uuid("The workset's id")}
    document = Map.put(workset, "document_id", Schema.uuid("A document owned by this workset"))

    content = %{
      "title" => Schema.string("Document title"),
      "markdown" => Schema.string("Free-form Markdown; empty content is allowed")
    }

    [
      tool(
        "workset_list",
        &__MODULE__.workset_list/2,
        "Find draft books (worksets) by title, description or completion status. Each result includes meta for selecting the relevant book across sessions. Defaults to open; use status=completed for finished books or status=all for both statuses. Archived books are listed only when archived=true.",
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
          "archived" => Schema.boolean("List archived worksets instead")
        },
        [],
        true
      ),
      tool(
        "workset_show",
        &__MODULE__.workset_show/2,
        "Read a workset and its document directory. Read individual documents as needed to resume work across sessions.",
        workset,
        ["workset_id"],
        true
      ),
      tool(
        "workset_create",
        &__MODULE__.workset_create/2,
        "Create a draft book (workset) of temporary documents around a purpose, such as planning, design, investigation or review. Starts open by default; no project or agent is required.",
        %{
          "title" => Schema.string("Workset title"),
          "status" => Schema.enum("Completion status; defaults to open", ["open", "completed"]),
          "meta" => %{
            "description" =>
              "Any JSON value with context for selecting this workset in later sessions, such as repository, branch or purpose. Defaults to an empty object.",
            "default" => %{}
          },
          "description" =>
            Schema.string("Purpose and context to help people and agents resume the work")
        },
        ["title"]
      ),
      tool(
        "workset_update",
        &__MODULE__.workset_update/2,
        "Update the workset title, description, completion status or meta at the user's direction. Set status to completed to finish or open to reopen. Completion permits editing; archiving is separate.",
        Map.merge(workset, %{
          "title" => Schema.string("New title"),
          "description" => Schema.string("New description; empty clears it"),
          "status" => Schema.enum("New completion status", ["open", "completed"]),
          "meta" => %{
            "description" =>
              "Replace the entire meta JSON value; omitted preserves it, null clears it. Read and retain any existing keys you still need. Returned by workset_list for selection across sessions."
          }
        }),
        ["workset_id"]
      ),
      tool(
        "workset_archive",
        &__MODULE__.workset_archive/2,
        "Archive a workset, preserving all documents and history. Archived worksets are readable but cannot be edited.",
        workset,
        ["workset_id"]
      ),
      tool(
        "workset_restore",
        &__MODULE__.workset_restore/2,
        "Restore an archived workset so its documents can be edited again.",
        workset,
        ["workset_id"]
      ),
      tool(
        "workset_document_list",
        &__MODULE__.workset_document_list/2,
        "List a workset's document directory. Optional q searches titles and Markdown literally; results omit bodies.",
        Map.put(workset, "q", Schema.string("Optional text to find in titles or Markdown")),
        ["workset_id"],
        true
      ),
      tool(
        "workset_document_show",
        &__MODULE__.workset_document_show/2,
        "Read the current Markdown and version. Use this version as base_version when updating.",
        document,
        ["workset_id", "document_id"],
        true
      ),
      tool(
        "workset_document_create",
        &__MODULE__.workset_document_create/2,
        "Save a Markdown document directly inside a draft book. It requires no proposal, adoption or topic and does not enter the ordinary document library. For Sketchbook, put each design in its own closed, top-level ```html title=\"Design name\" fence with self-contained HTML/CSS/JS. This tool saves Markdown; it does not validate or run the preview.",
        Map.merge(workset, content),
        ["workset_id", "title"]
      ),
      tool(
        "workset_document_update",
        &__MODULE__.workset_document_update/2,
        "Directly replace the draft book document's title and/or entire Markdown and retain history. To change one Sketchbook design, preserve the other blocks and prose in the replacement. Requires the version read. On stale_review_document, reread and reconcile; never blindly overwrite. Empty Markdown clears the body. To restore history, save that snapshot against the current version.",
        document
        |> Map.merge(content)
        |> Map.put(
          "base_version",
          Schema.integer("The current version read before editing", minimum: 1)
        ),
        ["workset_id", "document_id", "base_version"]
      ),
      tool(
        "workset_document_revisions",
        &__MODULE__.workset_document_revisions/2,
        "List saved versions, newest first, without bodies. These are history snapshots, not pending proposals.",
        document,
        ["workset_id", "document_id"],
        true
      ),
      tool(
        "workset_document_revision",
        &__MODULE__.workset_document_revision/2,
        "Read a specific historical Markdown snapshot belonging to this workset document.",
        Map.put(document, "revision_id", Schema.uuid("The revision's id")),
        ["workset_id", "document_id", "revision_id"],
        true
      )
    ]
  end

  def workset_list(args, _ctx) do
    args =
      Map.update(args, "status", "open", fn
        "all" -> nil
        status -> status
      end)

    Reply.run(fn ->
      with {:ok, filters} <- ReviewFilter.parse(args) do
        %{worksets: Enum.map(Reviews.list_reviews(filters), &WorksetJSON.summary/1)}
        |> Reply.as_json()
      end
    end)
  end

  def workset_show(%{"workset_id" => id}, _ctx), do: Reply.run(fn -> detail(id) end)

  def workset_create(args, _ctx), do: Reply.run(fn -> create(args) end)

  def workset_update(%{"workset_id" => id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, workset} <- Reviews.update_review(id, args), do: detail(workset.id)
    end)
  end

  def workset_archive(%{"workset_id" => id}, _ctx), do: archive(id, true)
  def workset_restore(%{"workset_id" => id}, _ctx), do: archive(id, false)

  def workset_document_list(%{"workset_id" => id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, q} <- ReviewFilter.query(args) do
        %{documents: Enum.map(Reviews.list_documents(id, q), &WorksetJSON.document_summary/1)}
        |> Reply.as_json()
      end
    end)
  end

  def workset_document_show(%{"workset_id" => id, "document_id" => document_id}, _ctx) do
    Reply.run(fn ->
      Reviews.get_document!(id, document_id) |> WorksetJSON.document() |> Reply.as_json()
    end)
  end

  def workset_document_create(%{"workset_id" => id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, document} <- Reviews.create_document(id, args),
           do: document |> WorksetJSON.document() |> Reply.as_json()
    end)
  end

  def workset_document_update(%{"workset_id" => id, "document_id" => document_id} = args, _ctx) do
    Reply.run(fn ->
      with {:ok, document} <- Reviews.update_document(id, document_id, args),
           do: document |> WorksetJSON.document() |> Reply.as_json()
    end)
  end

  def workset_document_revisions(%{"workset_id" => id, "document_id" => document_id}, _ctx) do
    Reply.run(fn ->
      %{
        revisions:
          Enum.map(Reviews.list_revisions(id, document_id), &WorksetJSON.revision_summary/1)
      }
      |> Reply.as_json()
    end)
  end

  def workset_document_revision(
        %{"workset_id" => id, "document_id" => document_id, "revision_id" => revision_id},
        _ctx
      ) do
    Reply.run(fn ->
      Reviews.get_revision!(id, document_id, revision_id)
      |> WorksetJSON.revision()
      |> Reply.as_json()
    end)
  end

  defp archive(id, archived) do
    Reply.run(fn ->
      with {:ok, workset} <- Reviews.set_archived(id, archived), do: detail(workset.id)
    end)
  end

  defp create(args) do
    with {:ok, workset} <- Reviews.create_review(args) do
      detail(workset.id)
    end
  end

  defp detail(id) do
    %{data: workset} =
      WorksetJSON.show(%{workset: Reviews.get_review!(id), documents: Reviews.list_documents(id)})

    Reply.as_json(workset)
  end

  defp tool(name, handler, description, properties, required, read_only \\ false) do
    opts = [description: description, input_schema: Schema.object(properties, required)]
    opts = if read_only, do: Keyword.put(opts, :annotations, Tool.read_only()), else: opts
    Tool.new(name, handler, opts)
  end
end
