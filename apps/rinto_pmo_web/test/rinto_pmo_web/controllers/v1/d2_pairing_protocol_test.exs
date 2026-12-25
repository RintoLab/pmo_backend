defmodule RintoPMOWeb.V1.D2PairingProtocolTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.{Annotations, Documents, Search}
  alias RintoPMO.Documents.{ChunkIndex, NativeDocuments, ScopeTransfer}

  setup do
    stub_with(RintoPMO.DocumentsMock, Documents)
    stub_with(RintoPMO.AnnotationsMock, Annotations)
    stub_with(RintoPMO.SearchMock, Search)
    :ok
  end

  test "native preview, detail, lock and category slot use explicit D2 projections", c do
    assert %{"data" => %{"id" => cat}} =
             post_json("/document-categories", %{"name" => "Operational"}, 201)

    args = %{
      "scope" => "native",
      "title" => "Retention",
      "markdown" => "# Retention\r\n\r\nKeep 7 days.  \r\n"
    }

    assert %{
             "data" => %{
               "blocks" => [
                 %{"role" => "title", "content" => "Retention"},
                 %{"role" => "body", "content" => source}
               ]
             }
           } =
             post_json("/documents/preview_blocks", args, 200)

    assert source == args["markdown"]

    assert %{
             "data" =>
               %{
                 "id" => id,
                 "scope" => "native",
                 "scope_binding_id" => binding,
                 "locked" => false,
                 "category_id" => nil,
                 "content_format" => "blocks_v2",
                 "creator_id" => owner,
                 "last_updated_by_id" => owner,
                 "latest_revision" => %{"id" => revision}
               } = initial
           } =
             post_json("/documents", args, 201)

    assert owner == c.current_actor.id
    assert is_binary(binding)
    refute Map.has_key?(initial, "status")
    refute Map.has_key?(initial, "kind")

    path = "/documents/#{id}"

    assert %{
             "data" => %{
               "scope" => "native",
               "publish_mode" => "direct",
               "latest_revision" => %{"id" => ^revision}
             }
           } = get_json(path)

    assert %{
             "data" => %{
               "locked" => true,
               "publish_mode" => "manual",
               "scope_binding_id" => ^binding,
               "latest_revision" => %{"id" => ^revision}
             }
           } =
             put_json(
               path <> "/publish-lock",
               Map.merge(head(initial), %{"expected_locked" => false, "locked" => true}),
               200
             )

    query = "/documents/library?scope=native&category_id=none"

    assert %{
             "data" => [%{"id" => ^id, "latest_revision" => %{"title" => "Retention"}}],
             "total" => 1
           } = get_json(query)

    assert %{"data" => %{"category_id" => ^cat, "latest_revision" => %{"id" => ^revision}}} =
             patch_json(path, Map.put(head(initial), "category_id", cat), 200)

    assert %{"data" => [], "total" => 0} = get_json(query)

    assert %{"data" => [%{"id" => ^id}], "total" => 1} =
             get_json("/documents/library?scope=native&category_id=#{cat}")
  end

  test "native direct publication maps two client refs and moves the surviving logical block",
       c do
    {:ok, doc} =
      NativeDocuments.create(c.current_actor, %{
        "scope" => "native",
        "title" => "Separate title",
        "markdown" => "## Z\nZ\n\n## A\nA"
      })

    [title, z, a] = doc.latest_revision.blocks
    path = "/documents/#{doc.id}/content"

    base = %{
      "scope" => "native",
      "scope_binding_id" => doc.scope_binding_id,
      "base_revision_id" => doc.latest_revision.id,
      "intent" => "publish_now",
      "expected_mode" => "direct"
    }

    x = %{
      "op" => "insert_after",
      "after_block_id" => a.block_id,
      "client_ref" => "x",
      "content" => "## X\nX\n"
    }

    y = %{
      "op" => "insert_after",
      "after_client_ref" => "x",
      "client_ref" => "y",
      "content" => "## Y\nY\n"
    }

    move = %{"op" => "move_after", "block_id" => z.block_id, "after_client_ref" => "y"}

    assert %{
             "data" => %{
               "outcome" => "published",
               "inserted_block_ids" => %{"x" => xid, "y" => yid},
               "revision" => %{"id" => revision, "creator_id" => creator, "blocks" => blocks}
             }
           } =
             put_json(path, Map.put(base, "block_ops", [x, y, move]), 201)

    assert creator == c.current_actor.id

    assert Enum.map(blocks, & &1["block_id"]) == [
             title.block_id,
             a.block_id,
             xid,
             yid,
             z.block_id
           ]

    assert %{"data" => %{"revision_id" => ^revision, "markdown" => body}} = get_json(path)
    assert body == a.content <> x["content"] <> y["content"] <> z.content

    invalid =
      Map.merge(base, %{
        "base_revision_id" => revision,
        "block_ops" => [x, %{y | "client_ref" => "x"}]
      })

    assert %{"error" => "validation_error"} = put_json(path, invalid, 422)
    assert %{"data" => %{"revision_id" => ^revision, "markdown" => ^body}} = get_json(path)
  end

  test "legacy requirement metadata, own copy and modern preview/publish do not require guessing",
       c do
    req = insert(:requirement)

    {:ok, doc} =
      Documents.create_document(%{
        actor_id: c.current_actor.id,
        requirement_id: req.id,
        title: "Retention",
        markdown: "Keep 7 days."
      })

    path = "/documents/#{doc.id}"

    assert %{
             "data" =>
               %{
                 "scope" => "requirement",
                 "scope_binding_id" => binding,
                 "status" => "draft",
                 "content_format" => "blocks_v2",
                 "requirement_id" => requirement
               } = detail
           } = get_json(path)

    assert binding == doc.scope_binding_id and requirement == req.id
    input = head(detail)
    assert %{"data" => %{"status" => "formal"}} = post_json(path <> "/formalize", input, 200)

    own = path <> "/content?working_copy=true&actor_id=me"

    assert %{
             "data" => %{
               "scope" => "requirement",
               "content_format" => "blocks_v2",
               "working_copies" => [
                 %{"id" => nil, "version" => 0, "base_revision_id" => original}
               ]
             }
           } = get_json(own)

    body =
      Map.merge(input, %{
        "intent" => "proposal_only",
        "expected_mode" => "manual",
        "working_copy_id" => nil,
        "working_copy_version" => 0,
        "title" => "New title"
      })

    assert %{
             "data" => %{
               "outcome" => "working_copy_saved",
               "working_copy" => %{
                 "id" => copy_id,
                 "base_revision_id" => ^original,
                 "version" => 1
               }
             }
           } =
             put_json(path <> "/content", body, 200)

    continued =
      Map.merge(body, %{
        "working_copy_id" => copy_id,
        "working_copy_version" => 1,
        "title" => "Reviewed title"
      })

    assert %{
             "data" => %{
               "working_copy" => %{
                 "id" => ^copy_id,
                 "base_revision_id" => ^original,
                 "version" => 2
               }
             }
           } =
             put_json(path <> "/content", continued, 200)

    assert %{"error" => "working_copy_conflict"} = put_json(path <> "/content", continued, 409)

    assert %{
             "data" => [%{"id" => change}],
             "meta" => %{
               "scope" => "requirement",
               "scope_binding_id" => ^binding,
               "requirement_id" => ^requirement,
               "status" => "formal",
               "proposal_count" => 1,
               "pending_count" => 0
             }
           } =
             get_json(path <> "/proposals?actor_id=#{c.current_actor.id}")

    assert %{"data" => [], "meta" => %{"proposal_count" => 1}} =
             get_json(path <> "/proposals?actor_id=#{UUIDv7.generate()}")

    entry = Map.merge(input, %{"expected_mode" => "manual", "proposal_ids" => [change]})

    assert %{
             "preview_match" => match,
             "previews" => [
               %{
                 "expected_selection" => selection,
                 "after" => %{"title" => "Reviewed title", "markdown" => "Keep 7 days."}
               }
             ]
           } = post_json(path <> "/commit", Map.put(entry, "action", "preview"), 200)

    assert %{
             "publications" => [
               %{
                 "scope" => "requirement",
                 "status" => "formal",
                 "previous_revision_id" => ^original,
                 "accepted" => [^change],
                 "current_revision_id" => published
               }
             ]
           } =
             post_json(
               path <> "/commit",
               Map.merge(entry, %{
                 "action" => "publish",
                 "preview_match" => match,
                 "expected_selection" => selection
               }),
               201
             )

    assert published != original

    assert %{
             "data" => %{
               "working_copies" => [
                 %{"id" => nil, "version" => 0, "base_revision_id" => ^published}
               ]
             }
           } = get_json(own)
  end

  test "native search returns verified logical block and byte offsets plus index completeness",
       c do
    {:ok, ready} =
      NativeDocuments.create(c.current_actor, %{
        "scope" => "native",
        "title" => "",
        "markdown" => "旧🙂history"
      })

    {:ok, _building} =
      NativeDocuments.create(c.current_actor, %{
        "scope" => "native",
        "title" => "Pending",
        "markdown" => "Not indexed"
      })

    vector = List.duplicate(0.2, 1024)
    revision = ready.latest_revision

    assert :ok =
             ChunkIndex.fill(revision.id, ChunkIndex.profile(), fn ["旧🙂history"] ->
               {:ok, [vector]}
             end)

    expect(RintoPMO.AIMock, :embed_query, fn "history" -> {:ok, vector} end)

    expect(RintoPMO.AIMock, :rerank, fn "history", ["旧🙂history"] ->
      {:ok, [%{index: 0, score: 0.9}]}
    end)

    assert %{"data" => [hit], "index_status" => "incomplete"} =
             get_json("/search?q=history&type=block")

    assert hit["revision_id"] == revision.id and
             hit["block_id"] == List.last(revision.blocks).block_id

    assert hit["start_byte"] == 0 and hit["end_byte"] == byte_size("旧🙂history")
    refute Map.has_key?(hit, "document_block_id")
  end

  test "one requirement search sees created and transferred blocks_v2 docs, then discards a hit moved during rerank",
       c do
    req = insert(:requirement)
    elsewhere = insert(:requirement)
    vector = List.duplicate(0.2, 1024)

    {:ok, created} =
      Documents.create_document(%{
        actor_id: c.current_actor.id,
        requirement_id: req.id,
        title: "First",
        markdown: "first retention"
      })

    [_title_block, body_block] = created.latest_revision.blocks

    assert :ok =
             ChunkIndex.fill(created.latest_revision.id, ChunkIndex.profile(), fn [
                                                                                    "First",
                                                                                    "first retention"
                                                                                  ] ->
               {:ok, [vector, vector]}
             end)

    {:ok, native} =
      NativeDocuments.create(c.current_actor, %{
        "scope" => "native",
        "title" => "D2",
        "markdown" => "D2 retention"
      })

    {:ok, attached} =
      ScopeTransfer.perform(native.id, c.current_actor, %{
        "scope" => "native",
        "scope_binding_id" => native.scope_binding_id,
        "base_revision_id" => native.latest_revision.id,
        "expected_requirement_id" => nil,
        "expected_mode" => "direct",
        "requirement_id" => req.id
      })

    assert :ok =
             ChunkIndex.fill(native.latest_revision.id, ChunkIndex.profile(), fn [
                                                                                   "D2",
                                                                                   "D2 retention"
                                                                                 ] ->
               {:ok, [vector, vector]}
             end)

    {:ok, unrelated} =
      NativeDocuments.create(c.current_actor, %{
        "scope" => "native",
        "title" => "",
        "markdown" => "Globally similar but not in the target"
      })

    assert :ok =
             ChunkIndex.fill(unrelated.latest_revision.id, ChunkIndex.profile(), fn [_] ->
               {:ok, [vector]}
             end)

    expect(RintoPMO.AIMock, :embed_query, fn "retention" -> {:ok, vector} end)

    expect(RintoPMO.AIMock, :rerank, fn "retention", texts ->
      d2_idx = Enum.find_index(texts, &(&1 == "D2 retention"))
      first_idx = Enum.find_index(texts, &(&1 == "first retention"))
      assert is_integer(d2_idx) and is_integer(first_idx)

      assert {:ok, _} =
               ScopeTransfer.perform(attached.id, c.current_actor, %{
                 "scope" => "requirement",
                 "scope_binding_id" => attached.scope_binding_id,
                 "base_revision_id" => attached.latest_revision.id,
                 "expected_requirement_id" => req.id,
                 "expected_mode" => "direct",
                 "expected_status" => "draft",
                 "requirement_id" => elsewhere.id
               })

      {:ok, [%{index: d2_idx, score: 0.99}, %{index: first_idx, score: 0.8}]}
    end)

    assert %{"data" => [hit], "index_status" => "ready"} =
             get_json("/search?q=retention&type=block&scope=requirement&requirement_id=#{req.id}")

    assert hit["document_id"] == created.id and hit["revision_id"] == created.latest_revision.id

    assert hit["block_id"] == body_block.block_id and hit["start_byte"] == 0 and
             hit["end_byte"] == byte_size(body_block.content)

    assert %{"error" => "validation_error"} =
             api_conn()
             |> get("/api/v1/search?q=retention&type=block&requirement_id=#{req.id}")
             |> json_response(422)

    expect(RintoPMO.AIMock, :embed_query, fn "down" -> {:error, {:transport, :unavailable}} end)

    assert %{"error" => "search_unavailable"} =
             api_conn() |> get("/api/v1/search?q=down&type=block") |> json_response(503)
  end

  test "native notes require an exact UTF-8 anchor and archive stops new discussion writes", c do
    {:ok, d} =
      NativeDocuments.create(c.current_actor, %{
        "scope" => "native",
        "title" => "",
        "markdown" => "甲🙂甲🙂"
      })

    {:ok, foreign} =
      NativeDocuments.create(c.current_actor, %{
        "scope" => "native",
        "title" => "Foreign",
        "markdown" => ""
      })

    path = "/documents/#{d.id}"
    revision = d.latest_revision
    block = List.last(revision.blocks)
    endpoint = path <> "/annotations"

    input = %{
      "content" => "Discuss the second selection",
      "revision_id" => revision.id,
      "block_id" => block.block_id
    }

    assert %{"error" => "validation_error"} =
             post_json(endpoint, Map.drop(input, ["revision_id"]), 422)

    assert %{"error" => "validation_error"} =
             post_json(
               endpoint,
               Map.put(input, "selection", %{"start" => 4, "end" => 7, "quote" => "🙂"}),
               422
             )

    assert %{"error" => "validation_error"} =
             post_json(endpoint, Map.put(input, "selection", %{"start" => 7, "end" => 14}), 422)

    assert %{"error" => "validation_error"} =
             post_json(
               endpoint,
               Map.put(input, "selection", %{"start" => 7, "end" => 14, "quote" => "wrong"}),
               422
             )

    assert %{"data" => %{"id" => note, "selected_text" => "甲🙂"}} =
             post_json(
               endpoint,
               Map.put(input, "selection", %{"start" => 7, "end" => 14, "quote" => "甲🙂"}),
               201
             )

    note_path = endpoint <> "/#{note}"

    assert %{"error" => "validation_error"} =
             post_json(
               note_path <> "/confirm",
               %{"confirmed_by_revision_id" => foreign.latest_revision.id},
               422
             )

    assert response(delete(api_conn(), "/api/v1" <> path), 204) == ""
    assert %{"data" => %{"selected_text" => "甲🙂"}} = get_json(note_path)

    assert %{"error" => "document_read_only"} =
             post_json(note_path <> "/replies", %{"content" => "Read only"}, 409)
  end

  defp head(d) do
    base = %{
      "scope" => d["scope"],
      "scope_binding_id" => d["scope_binding_id"],
      "base_revision_id" => d["latest_revision"]["id"]
    }

    if d["scope"] == "requirement",
      do: Map.put(base, "expected_requirement_id", d["requirement_id"]),
      else: base
  end

  defp get_json(path), do: api_conn() |> get("/api/v1" <> path) |> json_response(200)

  defp post_json(path, body, status),
    do: api_conn() |> post("/api/v1" <> path, body) |> json_response(status)

  defp put_json(path, body, status),
    do: api_conn() |> put("/api/v1" <> path, body) |> json_response(status)

  defp patch_json(path, body, status),
    do: api_conn() |> patch("/api/v1" <> path, body) |> json_response(status)

  defp api_conn, do: authenticate(build_conn())
end
