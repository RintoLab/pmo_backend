defmodule RintoPMOWeb.MCP.DraftBookTools do
  @moduledoc "The public draft book tools over the existing workset contexts."

  alias RintoPMO.{Reviews, WorksetPrototypes}
  alias RintoPMOWeb.DraftBookContentPage
  alias RintoPMOWeb.MCP.{Reply, Schema, Tool}
  alias RintoPMOWeb.V1.{ReviewFilter, WorksetJSON}

  def register(server),
    do: Tool.register(server, book_tools() ++ document_tools() ++ prototype_tools())

  defp book_tools do
    book = book_schema()

    fields = %{
      "title" => Schema.string("Draft book title"),
      "description" => Schema.string("Purpose and context; empty clears it"),
      "status" =>
        Schema.enum(
          "Completion status; a completed draft book remains editable",
          ~w(open completed)
        ),
      "meta" => %{
        "description" =>
          "Context as any JSON value; replaces the whole value. Omit to keep it on update; null clears it."
      }
    }

    [
      tool(
        "list",
        &list/2,
        "Find draft books by title or description. Returns summaries, not document directories or versions. Completion and archive filters are independent.",
        %{
          "q" => Schema.string("Text to find literally in the title or description"),
          "status" =>
            Schema.enum("Completion filter; defaults to open", ~w(open completed all))
            |> Map.put("default", "open"),
          "archived" => Schema.boolean("List archived books instead of non-archived books")
        },
        [],
        annotations: Tool.read_only()
      ),
      tool(
        "create",
        &create/2,
        "Create a draft book. Defaults to open and not archived.",
        fields,
        ["title"]
      ),
      tool(
        "update",
        &update/2,
        "Change a draft book's title, description, status or meta. Omitted fields are kept.",
        Map.merge(book, fields),
        ["draft_book_id"]
      ),
      tool(
        "archive",
        &set_archived(&1, &2, true),
        "Archive a draft book, preserving its status, documents, history and prototypes. Restore it before editing.",
        book,
        ["draft_book_id"]
      ),
      tool(
        "restore",
        &set_archived(&1, &2, false),
        "Restore a draft book so it and its contents can be edited again, without changing completion status.",
        book,
        ["draft_book_id"]
      )
    ]
  end

  defp document_tools do
    book = book_schema()
    document_id = Schema.uuid("The document's ID within the draft book")

    fields =
      Map.merge(book, %{
        "title" => Schema.string("Document title"),
        "markdown" => Schema.string("Whole Markdown body; empty content is allowed")
      })

    [
      tool(
        "document_create",
        &document_create/2,
        "Save a Markdown draft directly in a draft book without creating a formal document or proposal. Returns its ID and version 1.",
        fields,
        ~w(draft_book_id title)
      ),
      tool(
        "show_document",
        &show_document/2,
        "Read the current title, Markdown and version of a draft book document. " <>
          "Use page=content for bounded UTF-8 fragments; return next_cursor unchanged as cursor " <>
          "to the same tool until it is null. A changed head requires a new first page.",
        Map.merge(book, %{
          "document_id" => document_id,
          "page" => Schema.enum("Read current content fragments", ["content"]),
          "cursor" => Schema.string("Continue a previously returned current-content page")
        }),
        ~w(draft_book_id document_id),
        annotations: Tool.read_only()
      ),
      tool(
        "document_update",
        &document_update/2,
        "Update the title or replace the whole Markdown body, retaining history. Omitted fields are kept; empty Markdown clears the body. Only write against a known base version; on conflict, reconcile before retrying.",
        Map.merge(fields, %{
          "document_id" => document_id,
          "base_version" => Schema.integer("The known current document version", minimum: 1)
        }),
        ~w(draft_book_id document_id base_version)
      )
    ]
  end

  defp prototype_tools do
    file =
      Schema.object(
        %{
          "path" => Schema.string("Relative file path within the prototype"),
          "content_base64" => Schema.string("Standard Base64-encoded original file bytes")
        },
        ~w(path content_base64)
      )

    fields =
      Map.put(
        book_schema(),
        "files",
        Schema.array("Files to save together as a batch", file, min_items: 1)
      )

    [
      tool(
        "prototype_create",
        &prototype_create/2,
        "Create an independent static web prototype, not a Markdown document. It is not ready until its HTML entry file exists; the entry may be appended later.",
        Map.merge(fields, %{
          "title" => Schema.string("Prototype title"),
          "entry_path" => Schema.string("Relative .html or .htm entry path")
        }),
        ~w(draft_book_id title entry_path files)
      ),
      tool(
        "prototype_append_files",
        &prototype_append/2,
        "Append files at new paths only. A bad file, path conflict or size violation rejects the entire batch; existing bytes and the entry path never change.",
        Map.put(fields, "prototype_id", Schema.uuid("The prototype's ID within the draft book")),
        ~w(draft_book_id prototype_id files)
      )
    ]
  end

  defp list(args, _ctx) do
    args =
      Map.update(args, "status", "open", fn
        "all" -> nil
        status -> status
      end)

    Reply.run(fn ->
      with {:ok, filters} <- ReviewFilter.parse(args) do
        Reply.as_json(%{draft_books: Enum.map(Reviews.list_reviews(filters), &book_summary/1)})
      end
    end)
  end

  defp create(args, _ctx), do: reply(fn -> Reviews.create_review(args) end, &book_summary/1)

  defp update(%{"draft_book_id" => id} = args, _ctx),
    do: reply(fn -> Reviews.update_review(id, args) end, &book_summary/1)

  defp set_archived(%{"draft_book_id" => id}, _ctx, archived),
    do: reply(fn -> Reviews.set_archived(id, archived) end, &Map.take(&1, [:id, :archived_at]))

  defp document_create(%{"draft_book_id" => id} = args, _ctx),
    do: reply(fn -> Reviews.create_document(id, args) end, &document_summary/1)

  defp show_document(
         %{"draft_book_id" => id, "document_id" => doc, "page" => "content"} = args,
         ctx
       ) do
    Reply.run(fn ->
      case DraftBookContentPage.mcp(ctx, id, doc, args["cursor"]) do
        {:error, :content_read_changed} -> Reply.structured_error(:content_read_changed)
        {:ok, data} -> {:ok, Reply.as_json(data)}
        refusal -> refusal
      end
    end)
  end

  defp show_document(%{"cursor" => _}, _ctx),
    do: Reply.error(:bad_request, %{page: ["must be content when a cursor is supplied"]})

  defp show_document(%{"draft_book_id" => id, "document_id" => doc}, _ctx) do
    Reply.run(fn ->
      id
      |> Reviews.get_document!(doc)
      |> DraftBookContentPage.inline_mcp(fn document ->
        {book_id, packet} = document |> WorksetJSON.document() |> Map.pop(:workset_id)
        Map.put(packet, :draft_book_id, book_id)
      end)
      |> case do
        {:ok, value} ->
          Reply.as_json(value)

        {:error, :content_result_too_large, details} ->
          Reply.structured_error(:content_result_too_large, details)
      end
    end)
  end

  defp document_update(%{"draft_book_id" => id, "document_id" => doc} = args, _ctx),
    do: reply(fn -> Reviews.update_document(id, doc, args) end, &document_summary/1)

  defp prototype_create(%{"draft_book_id" => id} = args, _ctx),
    do: reply(fn -> WorksetPrototypes.create(id, args) end, &prototype_summary/1)

  defp prototype_append(
         %{"draft_book_id" => id, "prototype_id" => proto, "files" => files},
         _ctx
       ),
       do: reply(fn -> WorksetPrototypes.append(id, proto, files) end, &prototype_summary/1)

  defp book_summary(book),
    do: Map.take(book, [:id, :title, :description, :status, :archived_at, :meta])

  defp document_summary(document), do: Map.take(document, [:id, :version])

  defp prototype_summary(prototype) do
    %{
      prototype_id: prototype.id,
      entry_path: prototype.entry_path,
      ready: prototype.ready,
      file_count: prototype.file_count
    }
  end

  defp reply(operation, summarize) do
    Reply.run(fn ->
      with {:ok, item} <- operation.(), do: Reply.as_json(summarize.(item))
    end)
  end

  defp book_schema, do: %{"draft_book_id" => Schema.uuid("The draft book's ID")}

  defp tool(suffix, handler, description, properties, required, opts \\ []) do
    Tool.new(
      "draft_book-" <> suffix,
      handler,
      [description: description, input_schema: Schema.object(properties, required)] ++ opts
    )
  end
end
