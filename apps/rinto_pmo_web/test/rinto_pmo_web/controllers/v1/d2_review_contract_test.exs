defmodule RintoPMOWeb.V1.D2ReviewContractTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.{
    AIMock,
    Annotations,
    Documents,
    Embeddings,
    Links,
    PendingResolutionFixture,
    Repo,
    Search
  }

  alias RintoPMO.Annotations.{Annotation, AnnotationReply}
  alias RintoPMO.Documents.{ChangeSnapshot, NativeDocuments, NativeProposals}
  alias RintoPMO.Embeddings.Worker

  setup do
    stub_with(RintoPMO.DocumentsMock, Documents)
    stub_with(RintoPMO.AnnotationsMock, Annotations)
    stub_with(RintoPMO.LinksMock, Links)
    stub_with(RintoPMO.SearchMock, Search)
    :ok
  end

  test "pending preview, receipt, history and own save match the OpenAPI projections", c do
    schema = schemas()
    p = PendingResolutionFixture.seed(c.current_actor, insert(:multica_agent))
    route = "/documents/#{p.doc.id}/pending/#{p.p}/resolve"

    input =
      PendingResolutionFixture.command(
        p,
        "merge_publish",
        PendingResolutionFixture.insert("new bytes")
      )

    assert_schema(input, "PendingResolutionInput", schema)
    assert %{"data" => preview} = post_json(route, input, 200)
    assert_schema(preview, "PendingResolutionPreview", schema)

    confirm =
      Map.merge(input, %{"action" => "confirm", "preview_match" => preview["preview_match"]})

    assert_schema(confirm, "PendingResolutionInput", schema)
    assert %{"data" => result} = post_json(route, confirm, 201)
    assert_schema(result, "PendingResolutionResult", schema)

    assert %{"data" => [fact]} =
             get_json("/documents/#{p.doc.id}/pending-resolutions?pending_id=#{p.p}")

    assert_schema(fact, "PendingResolutionReceipt", schema)

    own =
      PendingResolutionFixture.seed(
        c.current_actor,
        c.current_actor,
        "Own edit",
        insert(:multica_agent)
      )

    path = "/documents/#{own.doc.id}/content"
    loaded = get_json(path <> "?working_copy=true&actor_id=me")
    assert_schema(loaded, "DocumentContentResponse", schema)

    attrs =
      Map.merge(PendingResolutionFixture.scope(own.doc), %{
        "intent" => "proposal_only",
        "expected_mode" => "manual",
        "working_copy_id" => own.blocker.working_copy_id,
        "working_copy_version" => own.blocker.working_copy_version,
        "resolve_pending_ids" => [own.p]
      })

    updated = authenticate(build_conn()) |> put("/api/v1" <> path, attrs) |> json_response(200)
    assert_schema(updated, "DocumentContentUpdateResponse", schema)

    assert %{
             "data" => %{
               "pending_resolutions" => [%{"outcome" => "saved_by_author", "pending_id" => id}]
             }
           } = updated

    assert id == own.p
  end

  test "title source has no body block ID, but the merge result identifies the published title",
       c do
    schema = schemas()
    owner = c.current_actor
    author = insert(:multica_agent)
    doc = native(owner, "Original title", "Body unchanged")
    {:ok, doc} = PendingResolutionFixture.lock(doc, owner, true)
    [title | _] = doc.latest_revision.blocks
    title_id = title.block_id

    assert {:ok, %{working_copy: source}} =
             PendingResolutionFixture.save(doc, author, %{"title" => "Author title"})

    assert {:ok, _} = PendingResolutionFixture.save(doc, owner, %{"title" => "Published title"})
    assert {:ok, %{proposals: proposals}} = NativeProposals.review(doc.id, owner)
    [selected] = Enum.filter(proposals, &(&1["actor_id"] == owner.id))
    {head, publication} = PendingResolutionFixture.publish_one(doc, owner, selected["id"])
    [%{pending: [pending]} = blocker] = publication.remaining
    id = pending["id"]
    assert %{"operation" => "title", "block_id" => nil} = pending

    ctx = %{doc: %{doc | latest_revision: head}, author: author, blocker: blocker}

    input =
      PendingResolutionFixture.command(ctx, "merge_publish", %{
        "operation" => "set_title",
        "title" => "Resolved title"
      })

    path = "/documents/#{doc.id}"
    route = path <> "/pending/#{id}/resolve"

    assert %{
             "data" =>
               %{
                 "source" => %{"operation" => "title", "block_id" => nil},
                 "effect" => %{
                   "operation" => "set_title",
                   "title" => "Resolved title"
                 }
               } = preview
           } = post_json(route, input, 200)

    assert_schema(preview, "PendingResolutionPreview", schema)

    assert %{"data" => result} =
             post_json(
               route,
               PendingResolutionFixture.confirm(input, %{preview_match: preview["preview_match"]}),
               201
             )

    assert_schema(result, "PendingResolutionResult", schema)

    assert %{
             "current_revision_id" => new_id,
             "resolution" => %{
               "pending_id" => ^id,
               "after_revision_id" => new_id,
               "outcome" => "merged_published",
               "source" => identity,
               "result" => %{"operation" => "set_title", "block_id" => ^title_id}
             }
           } = result

    assert identity["actor_id"] == author.id and identity["source_copy_id"] == source.id
    refute Map.has_key?(identity, "block_id")
    refute Map.has_key?(result["resolution"]["result"], "title")
    refute Map.has_key?(result, "inserted_block_ids")
    refute new_id == head.id

    assert %{
             "data" => [
               %{
                 "pending_id" => ^id,
                 "after_revision_id" => ^new_id,
                 "source" => %{"operation" => "title", "block_id" => nil},
                 "result" => %{
                   "operation" => "set_title",
                   "block_id" => ^title_id,
                   "title" => "Resolved title"
                 }
               } = history
             ]
           } = get_json(path <> "/pending-resolutions?pending_id=#{id}")

    assert_schema(history, "PendingResolutionReceipt", schema)

    assert %{
             "data" => %{
               "current_revision_id" => ^new_id,
               "blocks" => [
                 %{"role" => "title", "block_id" => ^title_id, "content" => "Resolved title"} | _
               ],
               "markdown" => "Body unchanged"
             }
           } = get_json(path <> "/content")
  end

  test "document and revision responses validate against OpenAPI for native and legacy requirements",
       c do
    target = native(c.current_actor, "Link target", "Other content")
    uri = "rinto://document/#{target.id}"
    req = insert(:requirement)
    writer = insert(:multica_agent)
    d = native(c.current_actor, "First title", "Link: #{uri}")
    past = d.latest_revision.id

    {:ok, note} =
      Annotations.create_annotation(d, %{
        "actor_id" => c.current_actor.id,
        "revision_id" => past,
        "content" => "Another link: #{uri}"
      })

    {:ok, _} =
      Annotations.create_reply(note, %{"actor_id" => writer.id, "content" => "Third link: #{uri}"})

    {:ok, %{current_revision_id: newest}} =
      Documents.update_scoped_content(
        d,
        writer,
        Map.merge(scope(d), %{
          "title" => "Changed title",
          "expected_mode" => "direct",
          "intent" => "publish_now"
        })
      )

    {:ok, legacy} =
      Documents.create_document(%{
        actor_id: c.current_actor.id,
        requirement_id: req.id,
        title: "Legacy title",
        markdown: "Legacy content"
      })

    {:ok, unbound} =
      Documents.create_document(%{actor_id: c.current_actor.id, title: "Unbound legacy"})

    schemas = schemas()
    list = get_json("/documents?requirement_id=all")
    assert_schema(list, "DocumentListResponse", schemas)

    for doc <- [d, legacy, unbound] do
      assert_schema(get_json("/documents/#{doc.id}"), "DocumentResponse", schemas)

      assert_schema(
        get_json("/documents/#{doc.id}/revisions"),
        "DocumentRevisionListResponse",
        schemas
      )

      revision = if doc.id == d.id, do: newest, else: doc.latest_revision.id

      assert_schema(
        get_json("/documents/#{doc.id}/revisions/#{revision}"),
        "DocumentRevisionResponse",
        schemas
      )
    end

    assert_schema(
      get_json("/documents/#{d.id}/revisions/#{past}"),
      "DocumentRevisionResponse",
      schemas
    )

    id = d.id
    owner = c.current_actor.id
    latest_actor = writer.id

    assert %{
             "scope" => "native",
             "creator_id" => ^owner,
             "last_updated_by_id" => ^latest_actor,
             "latest_revision" => %{"id" => ^newest, "title" => "Changed title"}
           } = Enum.find(list["data"], &(&1["id"] == id))

    assert %{"data" => %{"groups" => groups}} =
             get_json("/backlinks?target=" <> URI.encode_www_form(uri))

    backlinks = Enum.flat_map(groups, & &1["entries"])

    assert Enum.sort(Enum.map(backlinks, & &1["source_type"])) ==
             ~w(annotation annotation_reply document_block)

    assert Enum.all?(
             backlinks,
             &(&1["document_id"] == id and &1["document_title"] == "Changed title")
           )
  end

  test "quote validation pins no proposal on refusal; separate cross-block notes preserve exact ranges",
       c do
    d = native(c.current_actor, "Title", "甲🙂甲🙂\n\n# Other\n\n尾🙂")
    [_, first, second] = d.latest_revision.blocks
    id = d.id
    base = d.latest_revision.id
    endpoint = "/documents/#{id}/annotations"
    input = %{"content" => "Discuss", "revision_id" => base, "block_id" => first.block_id}
    range1 = %{"start" => 7, "end" => 14, "quote" => "甲🙂"}
    {offset, size} = :binary.match(second.content, "尾🙂")
    range2 = %{"start" => offset, "end" => offset + size, "quote" => "尾🙂"}

    assert %{"error" => "validation_error"} =
             post_json(endpoint, Map.put(input, "selection", [range1, range2]), 422)

    for {block, range} <- [{first, range1}, {second, range2}] do
      assert %{"data" => %{"id" => note}} =
               post_json(
                 endpoint,
                 Map.merge(input, %{"block_id" => block.block_id, "selection" => range}),
                 201
               )

      detail = get_json(endpoint <> "/" <> note)["data"]
      assert detail["revision_id"] == base and detail["block_id"] == block.block_id

      assert detail["selected_text"] == range["quote"] and
               detail["selection"] == Map.drop(range, ["quote"])
    end

    {:ok, locked} =
      NativeDocuments.update_lock(
        id,
        c.current_actor,
        Map.merge(scope(d), %{"locked" => true, "expected_locked" => false})
      )

    {:ok, _} =
      Documents.update_scoped_content(
        locked,
        c.current_actor,
        Map.merge(scope(d), %{
          "expected_mode" => "manual",
          "intent" => "proposal_only",
          "working_copy_id" => nil,
          "working_copy_version" => 0,
          "block_ops" => [
            %{"op" => "update", "block_id" => first.block_id, "content" => "甲🙂甲🙂 updated"}
          ]
        })
      )

    %{"data" => [%{"id" => proposal}]} = get_json("/documents/#{id}/proposals")
    diff_note = %{"proposal_id" => proposal, "side" => "after", "content" => "Discuss new text"}

    for wrong <- [Map.delete(range1, "quote"), Map.put(range1, "quote", "wrong")] do
      assert %{"error" => "validation_error"} =
               post_json(endpoint, Map.put(diff_note, "selection", wrong), 422)
    end

    assert Repo.aggregate(ChangeSnapshot, :count) == 0

    assert %{"data" => %{"selected_text" => "甲🙂", "selection" => %{"start" => 7, "end" => 14}}} =
             post_json(endpoint, Map.put(diff_note, "selection", range1), 201)

    assert Repo.aggregate(ChangeSnapshot, :count) == 1

    req = insert(:requirement)

    {:ok, legacy} =
      Documents.create_document(%{
        actor_id: c.current_actor.id,
        requirement_id: req.id,
        title: "Old",
        markdown: "甲🙂甲🙂"
      })

    [_title, old] = legacy.latest_revision.blocks

    assert %{"error" => "validation_error"} =
             post_json(
               "/documents/#{legacy.id}/annotations",
               %{
                 "revision_id" => legacy.latest_revision.id,
                 "block_id" => old.block_id,
                 "selection" => Map.delete(range1, "quote"),
                 "content" => "Missing quote rejected under blocks_v2"
               },
               422
             )

    assert %{"data" => %{"selected_text" => "甲🙂"}} =
             post_json(
               "/documents/#{legacy.id}/annotations",
               %{
                 "revision_id" => legacy.latest_revision.id,
                 "block_id" => old.block_id,
                 "selection" => range1,
                 "content" => "Exact quoted range accepted"
               },
               201
             )
  end

  test "search never compares old note or reply vectors to the new model, then finds both when rebuilt",
       c do
    d = native(c.current_actor, "Source", "甲🙂甲🙂")
    [_, block] = d.latest_revision.blocks
    base = d.latest_revision.id

    {:ok, note} =
      Annotations.create_annotation(d, %{
        "actor_id" => c.current_actor.id,
        "revision_id" => base,
        "block_id" => block.block_id,
        "content" => "keyword root",
        "selection" => %{"start" => 7, "end" => 14, "quote" => "甲🙂"}
      })

    {:ok, reply} =
      Annotations.create_reply(note, %{
        "actor_id" => c.current_actor.id,
        "content" => "keyword reply"
      })

    original = Application.fetch_env!(:rinto_pmo, :ai)
    on_exit(fn -> Application.put_env(:rinto_pmo, :ai, original) end)
    v1 = Embeddings.document_profile()
    old = [1.0 | List.duplicate(0.0, 1023)]
    new = [0.0, 1.0 | List.duplicate(0.0, 1022)]

    # Pre-migration embeddings have no provenance. Do not infer they belong
    # to whatever model happens to be configured on first start.
    note |> Ecto.Changeset.change(embedding: old) |> Repo.update!()
    reply |> Ecto.Changeset.change(embedding: old) |> Repo.update!()

    assert %{"data" => [], "index_status" => "building"} =
             get_json("/search?q=keyword&type=annotation")

    expect_fill(old)
    assert :ok = Worker.perform(%Oban.Job{})
    assert Repo.get!(Annotation, note.id).embedding_profile == v1
    assert Repo.get!(AnnotationReply, reply.id).embedding_profile == v1
    expect_rank(old, ["keyword root", "keyword reply"])

    assert %{"data" => [_], "index_status" => "ready"} =
             get_json("/search?q=keyword&type=annotation")

    Application.put_env(
      :rinto_pmo,
      :ai,
      Keyword.put(original, :embedding_model, "d2-review-next")
    )

    v2 = Embeddings.document_profile()
    refute v1 == v2
    # No mock expectations here: neither old vector is eligible even for recall.
    assert %{"data" => [], "index_status" => "building"} =
             get_json("/search?q=keyword&type=annotation")

    assert Repo.get!(AnnotationReply, reply.id).embedding_profile == v1

    expect(AIMock, :embed_documents, fn ["keyword root"] -> {:ok, [new]} end)
    expect(AIMock, :embed_documents, fn ["keyword reply"] -> {:error, :not_configured} end)
    assert :ok = Worker.perform(%Oban.Job{})
    expect_rank(new, ["keyword root"])

    assert %{"data" => [hit], "index_status" => "incomplete"} =
             get_json("/search?q=keyword&type=annotation")

    assert hit["revision_id"] == base and hit["start_byte"] == 7 and hit["end_byte"] == 14

    expect(AIMock, :embed_documents, fn ["keyword reply"] -> {:ok, [new]} end)
    assert :ok = Worker.perform(%Oban.Job{})
    assert Repo.get!(Annotation, note.id).embedding_profile == v2
    assert Repo.get!(AnnotationReply, reply.id).embedding_profile == v2
    expect_rank(new, ["keyword root", "keyword reply"])

    assert %{"data" => [hit], "index_status" => "ready"} =
             get_json("/search?q=keyword&type=annotation")

    assert hit["uri"] == "rinto://annotation/#{note.id}" and hit["block_id"] == block.block_id
  end

  defp expect_fill(vector) do
    for text <- ["keyword root", "keyword reply"] do
      expect(AIMock, :embed_documents, fn [^text] -> {:ok, [vector]} end)
    end
  end

  defp expect_rank(vector, expected) do
    expect(AIMock, :embed_query, fn "keyword" -> {:ok, vector} end)

    expect(AIMock, :rerank, fn "keyword", texts ->
      assert texts == expected
      {:ok, Enum.with_index(texts, fn _, index -> %{index: index, score: 0.5 + 0.1 * index} end)}
    end)
  end

  defp schemas do
    path = Path.expand("../../../../../../openapi.yaml", __DIR__)

    [spec] =
      :yamerl_constr.file(String.to_charlist(path), [:str_node_as_binary, map_node_format: :map])

    spec["components"]["schemas"] |> json_schema()
  end

  defp json_schema(%{"nullable" => true, "type" => type} = schema),
    do: schema |> Map.delete("nullable") |> Map.put("type", [type, "null"]) |> json_schema()

  defp json_schema(%{} = object),
    do: Map.new(object, fn {key, value} -> {key, json_schema(value)} end)

  defp json_schema(list) when is_list(list), do: Enum.map(list, &json_schema/1)
  defp json_schema(:null), do: nil
  defp json_schema(other), do: other

  defp assert_schema(payload, name, schemas) do
    root =
      JSV.build!(%{
        "$ref" => "#/components/schemas/#{name}",
        "components" => %{"schemas" => schemas}
      })

    assert {:ok, _} = JSV.validate(payload, root)
  end

  defp native(actor, title, body) do
    {:ok, doc} =
      NativeDocuments.create(actor, %{"scope" => "native", "title" => title, "markdown" => body})

    doc
  end

  defp scope(d),
    do: %{
      "scope" => "native",
      "scope_binding_id" => d.scope_binding_id,
      "base_revision_id" => d.latest_revision.id
    }

  defp get_json(path),
    do: authenticate(build_conn()) |> get("/api/v1" <> path) |> json_response(200)

  defp post_json(path, body, status),
    do: authenticate(build_conn()) |> post("/api/v1" <> path, body) |> json_response(status)
end
