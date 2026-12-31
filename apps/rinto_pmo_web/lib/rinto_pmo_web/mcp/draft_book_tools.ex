defmodule RintoPMOWeb.MCP.DraftBookTools do
  @moduledoc "The public draft book tools over the existing workset contexts."

  alias RintoPMO.Documents.RevisionDiscussion
  alias RintoPMO.{Repo, Reviews, WorksetPrototypes}
  alias RintoPMO.Reviews.{Authority, DocumentRevision, DraftBook}
  alias RintoPMOWeb.{DraftBookContentPage, Endpoint}
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}
  alias RintoPMOWeb.V1.{LabelFilterParams, ReviewFilter, WorksetJSON}

  @list_documents_salt "draft-book-list-documents:v1"
  @list_documents_max_age 300
  @list_documents_max_bytes 24_576

  def register(server),
    do:
      Tool.register(
        server,
        book_tools() ++ document_tools() ++ version_tools() ++ prototype_tools()
      )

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
        "list_documents",
        &list_documents/2,
        "List and filter documents inside one draft book by text and direct document labels. " <>
          "Label filtering and label payloads require tool:document-get_labels.",
        Map.merge(book, %{
          "q" => Schema.string("Literal substring to match in title or current body"),
          "label_ids" =>
            Schema.array(
              "Filter by direct document label UUIDs (1-50)",
              Schema.uuid("Label UUID"),
              min_items: 1,
              max_items: 50
            ),
          "label_match" => Schema.enum("Match any or all label_ids (default any)", ~w(any all)),
          "include_labels" =>
            Schema.boolean(
              "Include content_labels on each document (default true when authorized; explicit true requires tool:document-get_labels)"
            ),
          "limit" => Schema.integer("Page size (default 50)", minimum: 1, maximum: 100),
          "cursor" =>
            Map.put(
              Schema.string("Opaque continuation cursor from previous page"),
              "maxLength",
              2048
            )
        }),
        ~w(draft_book_id),
        annotations: Tool.read_only()
      ),
      tool(
        "document_create",
        &document_create/2,
        "Save a Markdown draft directly in a draft book without creating a formal document or proposal. Returns its ID and version 1. Same-origin PMO links in markdown are normalized to rinto:// URIs on save.",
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
        "Update the title or replace the whole Markdown body, retaining history. Omitted fields are kept; empty Markdown clears the body. Only write against a known base version; on conflict, reconcile before retrying. Same-origin PMO links in markdown are normalized to rinto:// URIs on save.",
        Map.merge(fields, %{
          "document_id" => document_id,
          "base_version" => Schema.integer("The known current document version", minimum: 1)
        }),
        ~w(draft_book_id document_id base_version)
      )
    ]
  end

  defp version_tools do
    item = Map.put(book_schema(), "document_id", Schema.uuid("The draft book item"))
    exact = Map.put(item, "revision_id", Schema.uuid("The exact business revision"))
    root = Map.put(exact, "annotation_id", Schema.uuid("Discussion root ID"))
    content = Schema.string("Discussion Markdown")
    parent = ~w(draft_book_id document_id)
    version = parent ++ ["revision_id"]

    anchor =
      Schema.object(
        %{
          "start" => Schema.integer("Inclusive UTF-8 byte offset", minimum: 0),
          "end" => Schema.integer("Exclusive UTF-8 byte offset", minimum: 1),
          "quote" => Schema.string("Exact selected source text")
        },
        ~w(start end quote)
      )

    [
      tool(
        "list_revisions",
        &list_revisions/2,
        "List business versions, without full text.",
        item,
        parent,
        annotations: Tool.read_only()
      ),
      tool("get_revision", &get_revision/2, "Read the exact business version.", exact, version,
        annotations: Tool.read_only()
      ),
      tool(
        "list_annotations",
        &list_annotations/2,
        "List or inspect exact-version discussion. Requires current show_document or get_revision; for a historical version requires get_revision.",
        root,
        version,
        annotations: Tool.read_only()
      ),
      tool(
        "create_annotation",
        &create_annotation/2,
        "Start a discussion on the entire version, a block, or an exact UTF-8 selection. Also requires full read of that version.",
        Map.merge(exact, %{
          "content" => content,
          "block_id" => Schema.uuid("Logical block ID"),
          "selection" => anchor
        }),
        version
      ),
      tool(
        "reply_annotation",
        &reply_annotation/2,
        "Reply to the root in that exact version. Also requires full read of that version.",
        Map.put(root, "content", content),
        version ++ ~w(annotation_id content)
      )
    ]
  end

  defp list_revisions(args, ctx) do
    version_reply(
      fn ->
        DraftBook.revisions(
          Caller.draft_book_caller(ctx),
          args["draft_book_id"],
          args["document_id"]
        )
      end,
      fn rows -> %{revisions: rows} end
    )
  end

  defp get_revision(args, ctx) do
    {book, item, version} = revision_target(args)

    version_reply(
      fn -> DraftBook.read_revision(Caller.draft_book_caller(ctx), book, item, version) end,
      &Map.put(WorksetJSON.revision(&1, include_content_ref: true), :draft_book_id, book)
    )
  end

  defp list_annotations(args, ctx) do
    caller = Caller.draft_book_caller(ctx)
    {_book, _item, business_rev_id} = target = revision_target(args)

    version_reply(
      fn ->
        with {:ok, {doc_id, phys_rev_id}} <- resolve_draft_book_revision(caller, target) do
          fetch_draft_book_annotations(
            caller,
            doc_id,
            phys_rev_id,
            args["annotation_id"],
            business_rev_id
          )
        end
      end,
      & &1
    )
  end

  defp fetch_draft_book_annotations(caller, doc_id, phys_rev_id, nil, business_rev_id) do
    with {:ok, notes} <- RevisionDiscussion.list_annotations(caller, doc_id, phys_rev_id) do
      {:ok, %{annotations: Enum.map(notes, &project_note(&1, business_rev_id))}}
    end
  end

  defp fetch_draft_book_annotations(caller, doc_id, phys_rev_id, aid, business_rev_id) do
    with {:ok, note} <- RevisionDiscussion.get_annotation(caller, doc_id, phys_rev_id, aid) do
      {:ok, project_note(note, business_rev_id)}
    end
  end

  defp create_annotation(args, ctx) do
    caller = Caller.draft_book_caller(ctx)
    {_book, _item, business_rev_id} = target = revision_target(args)

    version_reply(
      fn ->
        with {:ok, {doc_id, phys_rev_id}} <- resolve_draft_book_revision(caller, target),
             {:ok, result} <-
               RevisionDiscussion.create_annotation(
                 caller,
                 doc_id,
                 phys_rev_id,
                 Map.take(args, ~w(content block_id selection)),
                 error_mode: :mcp
               ) do
          {:ok, format_created_annotation(result, business_rev_id)}
        end
      end,
      & &1
    )
  end

  defp format_created_annotation(:committed, _business_rev_id), do: %{result: "committed"}
  defp format_created_annotation(note, business_rev_id), do: project_note(note, business_rev_id)

  defp reply_annotation(args, ctx) do
    caller = Caller.draft_book_caller(ctx)
    {_book, _item, business_rev_id} = target = revision_target(args)
    aid = args["annotation_id"]

    version_reply(
      fn ->
        with {:ok, {doc_id, phys_rev_id}} <- resolve_draft_book_revision(caller, target),
             {:ok, result} <-
               RevisionDiscussion.create_reply(
                 caller,
                 doc_id,
                 phys_rev_id,
                 aid,
                 Map.take(args, ["content"]),
                 error_mode: :mcp
               ) do
          {:ok, format_created_reply(result, aid, business_rev_id)}
        end
      end,
      & &1
    )
  end

  defp format_created_reply(:committed, _aid, _business_rev_id), do: %{result: "committed"}

  defp format_created_reply(reply, aid, business_rev_id),
    do: project_reply(reply, aid, business_rev_id)

  defp resolve_draft_book_revision(caller, {book_id, item_id, rev_id}) do
    with {:ok, auth} <- Authority.read(caller),
         true <- DraftBook.read_version?(auth, true) or {:error, :forbidden},
         {:ok, item} <- DraftBook.fetch_item(Repo, book_id, item_id),
         %DocumentRevision{} = rev <-
           Repo.get_by(DocumentRevision, document_id: item.id, id: rev_id),
         true <-
           DraftBook.read_version?(auth, rev.version == item.version) or {:error, :not_found},
         true <-
           (is_binary(rev.content_document_id) and is_binary(rev.document_revision_id)) or
             {:error, :content_integrity_error} do
      {:ok, {rev.content_document_id, rev.document_revision_id}}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp project_note(root, business_rev_id) do
    root
    |> Map.take([
      :actor_id,
      :inserted_at,
      :content,
      :block_id,
      :selection,
      :selected_text,
      :confirmed_at
    ])
    |> Map.merge(%{
      annotation_id: root.id,
      revision_id: business_rev_id,
      replies: Enum.map(root.replies || [], &project_reply(&1, root.id, business_rev_id))
    })
  end

  defp project_reply(reply, root_id, business_rev_id) do
    reply
    |> Map.take([:actor_id, :inserted_at, :position, :content])
    |> Map.merge(%{
      reply_id: reply.id,
      annotation_id: root_id,
      revision_id: business_rev_id
    })
  end

  defp version_reply(operation, summarize) do
    Reply.run(fn ->
      case operation.() do
        {:ok, value} -> value |> summarize.() |> Reply.as_json()
        {:error, code} when is_atom(code) -> Reply.structured_error(code)
        {:error, code, details} -> Reply.structured_error(code, details)
        result -> result
      end
    end)
  end

  defp revision_target(args),
    do: {args["draft_book_id"], args["document_id"], args["revision_id"]}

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

  defp document_create(%{"draft_book_id" => id} = args, ctx),
    do:
      write_reply(fn ->
        DraftBook.create(Caller.draft_book_caller(ctx), id, Map.delete(args, "draft_book_id"))
      end)

  defp show_document(
         %{"draft_book_id" => id, "document_id" => doc, "page" => "content"} = args,
         ctx
       ) do
    Reply.run(fn ->
      case DraftBookContentPage.mcp(ctx, id, doc, args["cursor"]) do
        {:ok, data} -> {:ok, Reply.as_json(data)}
        {:error, code} -> Reply.structured_error(code)
        {:error, code, details} -> Reply.structured_error(code, details)
      end
    end)
  end

  defp show_document(%{"cursor" => _}, _ctx),
    do: Reply.error(:bad_request, %{page: ["must be content when a cursor is supplied"]})

  defp show_document(%{"draft_book_id" => id, "document_id" => doc}, ctx) do
    Reply.run(fn ->
      with {:ok, item} <- DraftBook.read_document(Caller.draft_book_caller(ctx), id, doc),
           do: inline_reply(item)
    end)
  end

  defp inline_reply(item) do
    case DraftBookContentPage.inline_mcp(item, &mcp_document/1) do
      {:ok, value} ->
        Reply.as_json(value)

      {:error, :content_result_too_large, details} ->
        Reply.structured_error(:content_result_too_large, details)
    end
  end

  defp list_documents(args, ctx) do
    caller = Caller.document_caller(ctx)

    Reply.run(fn ->
      with {:ok, book_id} <- parse_book_id(args["draft_book_id"]),
           {:ok, q} <- ReviewFilter.query(args),
           {:ok, label_filter} <- LabelFilterParams.parse_mcp(args),
           {:ok, include_labels} <- parse_include_labels(args),
           {:ok, limit} <- parse_limit(args),
           {:ok, auth} <- Authority.read(caller),
           :ok <- Authority.need(auth, "tool:draft_book-list_documents"),
           {:ok, fetch_labels, labels_status, needs_label_read} <-
             authorize_directory_labels(auth, label_filter, include_labels),
           binding_hash =
             cursor_binding_hash({
               ctx.auth.actor_id,
               ctx.auth.credential_id,
               book_id,
               q,
               label_filter,
               include_labels,
               labels_status,
               limit
             }),
           {:ok, after_cursor} <- decode_list_cursor(args["cursor"], binding_hash),
           {:ok, %{items: items, has_more: has_more}} <-
             Reviews.list_book_documents(book_id,
               q: q,
               label_ids: label_filter[:label_ids],
               label_match: label_filter[:label_match] || "any",
               include_labels: fetch_labels,
               after_cursor: after_cursor,
               limit: limit
             ),
           {:ok, payload} <-
             build_directory_payload(
               book_id,
               items,
               has_more,
               fetch_labels,
               labels_status,
               binding_hash
             ),
           :ok <- recheck_list_documents(caller, needs_label_read or fetch_labels) do
        {:ok, Reply.as_json(payload)}
      else
        {:error, :content_result_too_large} ->
          Reply.structured_error(:content_result_too_large)

        error ->
          error
      end
    end)
  end

  defp parse_book_id(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :bad_request, %{draft_book_id: ["is invalid"]}}
    end
  end

  defp parse_book_id(_), do: {:error, :bad_request, %{draft_book_id: ["is invalid"]}}

  defp parse_include_labels(args) do
    case Map.fetch(args, "include_labels") do
      :error -> {:ok, :default}
      {:ok, true} -> {:ok, :explicit_true}
      {:ok, false} -> {:ok, :explicit_false}
      {:ok, _} -> {:error, :bad_request, %{include_labels: ["must be a boolean"]}}
    end
  end

  defp parse_limit(args) do
    case Map.get(args, "limit", 50) do
      limit when is_integer(limit) and limit in 1..100 -> {:ok, limit}
      _ -> {:error, :bad_request, %{limit: ["must be an integer between 1 and 100"]}}
    end
  end

  defp authorize_directory_labels(auth, label_filter, include_labels) do
    needs_label_read = Map.has_key?(label_filter, :label_ids)
    can_read_labels = Authority.allowed?(auth, "tool:document-get_labels")

    cond do
      (needs_label_read or include_labels == :explicit_true) and not can_read_labels ->
        {:error, :forbidden}

      include_labels == :explicit_false ->
        {:ok, false, "omitted", needs_label_read}

      can_read_labels ->
        {:ok, true, "included", true}

      true ->
        {:ok, false, "unauthorized", false}
    end
  end

  defp cursor_binding_hash(binding) do
    :crypto.hash(:sha256, :erlang.term_to_binary(binding, [:deterministic]))
  end

  defp decode_list_cursor(nil, _binding_hash), do: {:ok, nil}

  defp decode_list_cursor(token, binding_hash)
       when is_binary(token) and byte_size(token) in 1..2048 do
    case Phoenix.Token.decrypt(Endpoint, @list_documents_salt, token,
           max_age: @list_documents_max_age
         ) do
      {:ok, {^binding_hash, {inserted_at, id}}} -> {:ok, {inserted_at, id}}
      _ -> {:error, :bad_request, %{cursor: ["is invalid"]}}
    end
  end

  defp decode_list_cursor(_, _binding_hash), do: {:error, :bad_request, %{cursor: ["is invalid"]}}

  defp build_directory_payload(
         book_id,
         items,
         has_more,
         fetch_labels,
         labels_status,
         binding_hash
       ) do
    next_cursor =
      if has_more and items != [] do
        last = List.last(items)

        Phoenix.Token.encrypt(
          Endpoint,
          @list_documents_salt,
          {binding_hash, {last.inserted_at, last.id}}
        )
      else
        nil
      end

    fields =
      if fetch_labels,
        do: [
          :id,
          :title,
          :version,
          :content_document_id,
          :content_labels,
          :inserted_at,
          :updated_at
        ],
        else: [:id, :title, :version, :content_document_id, :inserted_at, :updated_at]

    payload = %{
      draft_book_id: book_id,
      documents: Enum.map(items, &Map.take(&1, fields)),
      content_labels_status: labels_status,
      next_cursor: next_cursor
    }

    if byte_size(JSON.encode!(payload)) <= @list_documents_max_bytes,
      do: {:ok, payload},
      else: {:error, :content_result_too_large}
  end

  defp recheck_list_documents(caller, require_label_read) do
    with {:ok, latest} <- Authority.read(caller),
         :ok <- Authority.need(latest, "tool:draft_book-list_documents") do
      if require_label_read,
        do: Authority.need(latest, "tool:document-get_labels"),
        else: :ok
    end
  end

  defp mcp_document(item) do
    {book_id, packet} =
      item |> WorksetJSON.document(include_content_ref: true) |> Map.pop(:workset_id)

    Map.put(packet, :draft_book_id, book_id)
  end

  defp document_update(%{"draft_book_id" => id, "document_id" => doc} = args, ctx),
    do:
      write_reply(fn ->
        DraftBook.update(
          Caller.draft_book_caller(ctx),
          id,
          doc,
          Map.drop(args, ~w(draft_book_id document_id))
        )
      end)

  defp write_reply(operation) do
    Reply.run(fn ->
      case operation.() do
        {:ok, %{result: "committed"} = receipt} -> Reply.as_json(receipt)
        {:ok, item} -> Reply.as_json(document_summary(item))
        {:error, code} when is_atom(code) -> Reply.structured_error(code)
        {:error, code, details} -> Reply.structured_error(code, details)
        error -> error
      end
    end)
  end

  defp prototype_create(%{"draft_book_id" => id} = args, _ctx),
    do: reply(fn -> WorksetPrototypes.create(id, args) end, &prototype_summary/1)

  defp prototype_append(
         %{"draft_book_id" => id, "prototype_id" => proto, "files" => files},
         _ctx
       ),
       do: reply(fn -> WorksetPrototypes.append(id, proto, files) end, &prototype_summary/1)

  defp book_summary(book),
    do: Map.take(book, [:id, :title, :description, :status, :archived_at, :meta])

  defp document_summary(%{result: "unchanged"} = document) do
    document
    |> Map.take([:id, :version, :result])
    |> maybe_put_content_ref(document)
  end

  defp document_summary(document) do
    document
    |> Map.take([:id, :version])
    |> maybe_put_content_ref(document)
  end

  defp maybe_put_content_ref(summary, %{document_id: doc_id, document_revision_id: rev_id})
       when is_binary(doc_id) and is_binary(rev_id) do
    Map.merge(summary, %{content_document_id: doc_id, document_revision_id: rev_id})
  end

  defp maybe_put_content_ref(summary, %{document_id: doc_id}) when is_binary(doc_id) do
    Map.put(summary, :content_document_id, doc_id)
  end

  defp maybe_put_content_ref(summary, _), do: summary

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
