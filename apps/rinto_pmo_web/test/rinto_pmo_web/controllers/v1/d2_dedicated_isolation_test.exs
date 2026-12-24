defmodule RintoPMOWeb.V1.D2DedicatedIsolationTest do
  use RintoPMOWeb.ConnCase, async: true

  import Ecto.Query

  alias RintoPMO.{
    Actors,
    Annotations,
    Cases,
    Documents,
    Links,
    Repo,
    Requirements,
    Reviews,
    Search
  }

  alias RintoPMO.Annotations.{Annotation, AnnotationReply}
  alias RintoPMO.Cases.{Access, Case}

  alias RintoPMO.Documents.{
    ChangeSnapshot,
    Document,
    DocumentBlock,
    DocumentRevision,
    NativeDocuments
  }

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Fact, FactRevision}
  alias RintoPMO.Links.Link
  alias RintoPMO.References.Resolver
  alias RintoPMO.Reviews.DocumentRevision, as: ReviewDocumentRevision
  alias RintoPMO.Reviews.{DraftBook, ReviewDocument}
  alias RintoPMOWeb.MCP.ResourceDetails

  @secret "dedicated synthetic content"

  setup c do
    stub_with(RintoPMO.DocumentsMock, Documents)
    stub_with(RintoPMO.AnnotationsMock, Annotations)
    stub_with(RintoPMO.References.ResolverMock, Resolver)
    stub_with(RintoPMO.SearchMock, Search)
    stub_with(RintoPMO.LinksMock, Links)

    d =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    r = Repo.insert!(%DocumentRevision{document_id: d.id, creator_id: c.current_actor.id})
    common = %{revision_id: r.id, actor_id: c.current_actor.id, content: @secret}

    Repo.insert!(
      struct!(
        DocumentBlock,
        Map.merge(common, %{role: :title, position: 0, block_id: UUIDv7.generate()})
      )
    )

    b =
      Repo.insert!(
        struct!(
          DocumentBlock,
          Map.merge(common, %{role: :body, position: 1, block_id: UUIDv7.generate()})
        )
      )

    a =
      Repo.insert!(%Annotation{
        document_id: d.id,
        actor_id: c.current_actor.id,
        revision_id: r.id,
        block_id: b.block_id,
        content: @secret
      })

    reply =
      Repo.insert!(%AnnotationReply{
        annotation_id: a.id,
        actor_id: c.current_actor.id,
        position: 0,
        content: @secret
      })

    p =
      Repo.insert!(%ChangeSnapshot{
        document_id: d.id,
        base_revision_id: r.id,
        actor_id: c.current_actor.id,
        computed_at: DateTime.utc_now(),
        change: %{"operation" => "title", "after" => @secret}
      })

    %{d: d, r: r, b: b, a: a, reply: reply, p: p, base: "/api/v1/documents/#{d.id}"}
  end

  test "ordinary directory, candidates, nested reads and every shared write refuse a dedicated identity",
       c do
    requirement = insert(:requirement)

    for path <- [
          "/api/v1/documents",
          "/api/v1/documents/library?scope=native",
          "/api/v1/documents?scope=requirement_candidates&requirement_id=#{requirement.id}"
        ] do
      assert %{"data" => []} = c.conn |> get(path) |> json_response(200)
    end

    for suffix <- [
          "",
          "/content",
          "/revisions",
          "/proposals",
          "/proposals/#{c.p.id}",
          "/annotations",
          "/annotations/#{c.a.id}"
        ] do
      assert_error_sent :not_found, fn -> get(c.conn, c.base <> suffix) end
    end

    # Unified exact revision endpoint also refuses orphan dedicated documents with JSON 404.
    assert_404(c.conn, :get, c.base <> "/revisions/#{c.r.id}", %{})

    assert %{"error" => "not_found"} = c.conn |> get(c.base <> "/labels") |> json_response(404)

    scope = %{"scope" => "native", "scope_binding_id" => nil, "base_revision_id" => c.r.id}

    for {verb, suffix, extras} <- [
          {:put, "/content",
           %{"intent" => "publish_now", "expected_mode" => "direct", "title" => "refuse"}},
          {:put, "/publish-lock", %{"expected_locked" => false, "locked" => true}},
          {:patch, "",
           %{
             "expected_mode" => "direct",
             "expected_requirement_id" => nil,
             "requirement_id" => requirement.id
           }},
          {:patch, "", %{"category_id" => nil}},
          {:post, "/formalize", %{}},
          {:post, "/file_breakdown", %{}},
          {:post, "/tasks/sync", %{}},
          {:post, "/commit",
           %{"action" => "preview", "expected_mode" => "manual", "proposal_ids" => [c.p.id]}},
          {:post, "/annotations/#{c.a.id}/replies", %{"content" => "Refuse"}},
          {:patch, "/annotations/#{c.a.id}/replies/#{c.reply.id}", %{"content" => "Refuse"}}
        ] do
      assert_404(c.conn, verb, c.base <> suffix, Map.merge(scope, extras))
    end

    entry =
      Map.merge(scope, %{
        "document_id" => c.d.id,
        "expected_mode" => "manual",
        "proposal_ids" => [c.p.id]
      })

    assert %{"error" => "not_found"} =
             c.conn
             |> post("/api/v1/commits", %{"action" => "preview", "commits" => [entry]})
             |> json_response(404)

    assert Repo.get!(DocumentRevision, c.r.id).is_latest
    assert Repo.get!(AnnotationReply, c.reply.id).content == @secret
    assert Repo.aggregate(Receipt, :count) == 0
  end

  test "templates, both backlink directions, resolve and ranked annotation path never disclose dedicated data",
       c do
    subjects = [
      {"document", c.d.id},
      {"block", c.b.block_id},
      {"annotation", c.a.id},
      {"proposal", c.p.id}
    ]

    uris = Enum.map(subjects, fn {type, id} -> "rinto://#{type}/#{id}" end)

    for {type, id} <- subjects do
      assert {:error, :not_found} = ResourceDetails.read(type, id, nil, %{}, nil)

      assert %{"error" => "not_found"} =
               c.conn |> get("/api/v1/references/target/#{type}/#{id}") |> json_response(404)
    end

    assert %{"data" => responses} =
             c.conn |> post("/api/v1/references/resolve", %{"uris" => uris}) |> json_response(200)

    assert Enum.map(responses, & &1["state"]) == List.duplicate("broken", 4)
    refute JSON.encode!(responses) =~ @secret

    {:ok, ordinary} =
      NativeDocuments.create(c.current_actor, %{
        "scope" => "native",
        "title" => "Visible",
        "markdown" => "Published source"
      })

    ordinary_block = List.last(ordinary.latest_revision.blocks)

    for {from_id, source, to_id} <- [
          {c.d.id, c.b.block_id, ordinary.id},
          {ordinary.id, ordinary_block.block_id, c.d.id}
        ] do
      Repo.insert!(%Link{
        source_document_id: from_id,
        source_type: "document_block",
        source_id: source,
        target_type: "document",
        target_id: to_id,
        label: @secret,
        position: 0
      })

      target = URI.encode_www_form("rinto://document/#{to_id}")

      assert %{"data" => %{"total" => 0, "groups" => []}} =
               c.conn |> get("/api/v1/backlinks?target=#{target}") |> json_response(200)
    end

    assert Links.rebuild(Repo)["document"] == 1
    refute Repo.exists?(from(l in Link, where: l.source_document_id == ^c.d.id))
    verify_note_search(c, ordinary, ordinary_block)
  end

  test "bound dedicated owners allow unified revision endpoints while staying isolated from native document surfaces",
       c do
    web_caller = {:web, c.current_actor.id, Actors.actor_token_generation()}

    # 1. DraftBook
    {:ok, book} = Reviews.create_review(%{"title" => "Bound Book"})

    {:ok, draft} =
      DraftBook.create(web_caller, book.id, %{"title" => "Bound Draft", "markdown" => "body"})

    draft_item = Repo.get!(ReviewDocument, draft.id)
    draft_rev = Repo.get_by!(ReviewDocumentRevision, document_id: draft_item.id, version: 1)

    # 2. Fact & 3. Habit
    knowledge_pairs =
      for type <- [:fact, :habit] do
        doc =
          Repo.insert!(%Document{
            is_native: false,
            content_format: :blocks_v2,
            status: nil,
            kind: nil
          })

        rev =
          Repo.insert!(%DocumentRevision{
            document_id: doc.id,
            creator_id: c.current_actor.id,
            is_latest: true
          })

        Repo.insert!(%DocumentBlock{
          revision_id: rev.id,
          actor_id: c.current_actor.id,
          block_id: UUIDv7.generate(),
          role: :title,
          position: 0,
          content: "Bound #{type}"
        })

        Repo.insert!(%DocumentBlock{
          revision_id: rev.id,
          actor_id: c.current_actor.id,
          block_id: UUIDv7.generate(),
          role: :body,
          position: 1,
          content: "Body"
        })

        fact =
          Repo.insert!(%Fact{
            type: type,
            content_source: :dedicated,
            document_id: doc.id,
            actor_id: c.current_actor.id,
            registered_at: DateTime.utc_now(),
            registered_via: %{"channel" => "web"}
          })

        Repo.insert!(%FactRevision{
          fact_id: fact.id,
          status: :confirmed,
          content_document_id: doc.id,
          document_revision_id: rev.id,
          proposed_at: DateTime.utc_now(),
          proposed_via: %{"channel" => "web"},
          reviewed_at: DateTime.utc_now(),
          reviewed_by: c.current_actor.id
        })

        {doc.id, rev.id}
      end

    # 4. Requirement body
    {:ok, {req, _}} =
      Requirements.create_requirement(web_caller, %{
        "title" => "Bound Req",
        "description" => "body"
      })

    # 5. Case
    {:ok, created_case} =
      Cases.Content.register(Access.web(c.current_actor), %{
        "request_id" => UUIDv7.generate(),
        "title" => "Bound Case",
        "markdown" => "body"
      })

    case_record = Repo.get!(Case, created_case["id"])

    bound_owners =
      [
        {draft_item.document_id, draft_rev.document_revision_id},
        {req.document_id, req.body_revision_id},
        {case_record.document_id, created_case["revision_id"]}
      ] ++ knowledge_pairs

    for {doc_id, rev_id} <- bound_owners do
      # Positive: unified revision read + annotations allowed with no-store
      rev_conn = get(c.conn, "/api/v1/documents/#{doc_id}/revisions/#{rev_id}")
      assert %{"data" => %{"id" => ^rev_id}} = json_response(rev_conn, 200)
      assert get_resp_header(rev_conn, "cache-control") == ["no-store"]

      assert %{"data" => []} =
               c.conn
               |> get("/api/v1/documents/#{doc_id}/revisions/#{rev_id}/annotations")
               |> json_response(200)

      # Negative: native document surfaces remain isolated (404)
      for suffix <- ["", "/revisions", "/annotations"] do
        assert_404(c.conn, :get, "/api/v1/documents/#{doc_id}#{suffix}", %{})
      end
    end

    # Native directory never includes dedicated owners
    assert %{"data" => []} = c.conn |> get("/api/v1/documents") |> json_response(200)

    assert %{"data" => []} =
             c.conn |> get("/api/v1/documents/library?scope=native") |> json_response(200)
  end

  defp verify_note_search(c, ordinary, block) do
    vector = List.duplicate(0.2, 1024)
    profile = RintoPMO.Embeddings.document_profile()
    c.a |> Ecto.Changeset.change(embedding: vector, embedding_profile: profile) |> Repo.update!()

    c.reply
    |> Ecto.Changeset.change(embedding: vector, embedding_profile: profile)
    |> Repo.update!()

    note =
      Repo.insert!(%Annotation{
        document_id: ordinary.id,
        revision_id: ordinary.latest_revision.id,
        actor_id: c.current_actor.id,
        block_id: block.block_id,
        content: "Visible thread"
      })

    Repo.insert!(%AnnotationReply{
      annotation_id: note.id,
      actor_id: c.current_actor.id,
      position: 0,
      content: "Visible reply",
      embedding: vector,
      embedding_profile: profile
    })

    expect(RintoPMO.AIMock, :embed_query, fn "reply" -> {:ok, vector} end)

    expect(RintoPMO.AIMock, :rerank, fn "reply", ["Visible reply"] ->
      {:ok, [%{index: 0, score: 0.8}]}
    end)

    assert %{"data" => [hit], "index_status" => "incomplete"} =
             c.conn |> get("/api/v1/search?q=reply&type=annotation") |> json_response(200)

    assert hit["uri"] == "rinto://annotation/#{note.id}"
    assert hit["revision_id"] == ordinary.latest_revision.id
  end

  defp assert_404(conn, verb, path, packet) do
    case Phoenix.ConnTest.dispatch(conn, @endpoint, verb, path, packet) do
      %{status: 404} = refusal -> assert %{"error" => "not_found"} = json_response(refusal, 404)
      other -> flunk("expected 404, got #{other.status} on #{verb} #{path}")
    end
  rescue
    Ecto.NoResultsError -> :ok
  end
end
