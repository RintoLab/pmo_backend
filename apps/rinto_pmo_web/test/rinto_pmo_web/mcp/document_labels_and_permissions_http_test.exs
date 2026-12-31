defmodule RintoPMOWeb.MCP.DocumentLabelsAndPermissionsHTTPTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query

  alias RintoPMO.Cases.{Access, Case, Content}
  alias RintoPMO.Documents.{Document, NativeDocuments}
  alias RintoPMO.Knowledge.{Fact, Facts, Labels, Manuscripts}
  alias RintoPMO.{MCPCredentials, Properties, Repo, Requirements, Reviews}
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMOWeb.MCP.{Capabilities, FixtureEndpoint, ResourceReleaseFixtureServer}
  alias RintoPMOWeb.MCP.Servers.All
  alias RintoPMOWeb.MCPHelpers

  @management "/api/v1/mcp-tokens"

  setup %{current_actor: owner} do
    Mox.stub_with(RintoPMO.DocumentsMock, RintoPMO.Documents)

    {:ok, %{options: [selected, shortlist, rejected]}} =
      Properties.create_property(
        %{
          "name" => "MCPDocTag-#{System.unique_integer([:positive])}",
          "options" => [
            %{"value" => "selected"},
            %{"value" => "shortlist"},
            %{"value" => "rejected"}
          ]
        },
        %{actor_id: owner.id, channel: "test"}
      )

    agent = insert(:multica_agent)

    %{
      owner: owner,
      agent: agent,
      selected: selected,
      shortlist: shortlist,
      rejected: rejected
    }
  end

  defp mcp_call(server, token, method, params \\ %{}) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", method)

    conn =
      case params["name"] || params["uri"] do
        nil -> conn
        name -> put_req_header(conn, "mcp-name", name)
      end

    dispatch(conn, server, :post, "/mcp", JSON.encode!(body))
    |> json_response(200)
  end

  defp call_tool(token, name, args) do
    mcp_call(RintoPMOWeb.Endpoint, token, "tools/call", %{
      "name" => name,
      "arguments" => args
    })
  end

  defp tool_names(token, endpoint \\ RintoPMOWeb.Endpoint) do
    %{"result" => %{"tools" => tools}} = mcp_call(endpoint, token, "tools/list")
    tools |> Enum.map(& &1["name"]) |> Enum.sort()
  end

  defp tool_json(response) do
    case response do
      %{"result" => %{"structuredContent" => data}} when is_map(data) ->
        data

      %{"result" => %{"content" => [%{"text" => text}]}} ->
        JSON.decode!(text)
    end
  end

  defp read_resource(token, uri) do
    %{"result" => %{"contents" => [%{"text" => text}]}} =
      mcp_call(RintoPMOWeb.Endpoint, token, "resources/read", %{"uri" => uri})

    JSON.decode!(text)
  end

  describe "r8.8 permissions catalog, shared tool visibility, and unpublished guard" do
    test "exposes 10 frozen permission entries in r8.8 catalog and enforces strict cross-domain isolation",
         %{conn: conn, owner: owner, agent: agent, selected: selected} do
      catalog = conn |> get(@management <> "/catalog") |> json_response(200)
      assert catalog["mapping_version"] == "r8.8"
      assert length(catalog["permissions"]) == 10

      expected_perm_keys =
        Enum.sort(~w(
          permission:case-document_label_bind
          permission:case-document_label_unbind
          permission:draft_book-document_label_bind
          permission:draft_book-document_label_unbind
          permission:fact-document_label_bind
          permission:fact-document_label_unbind
          permission:habit-document_label_bind
          permission:habit-document_label_unbind
          permission:requirement-document_label_bind
          permission:requirement-document_label_unbind
        ))

      assert Enum.map(catalog["permissions"], & &1["key"]) == expected_perm_keys

      for entry <- catalog["permissions"] do
        assert entry["kind"] == "permission"
        assert entry["name"] == String.trim_leading(entry["key"], "permission:")
        assert entry["aliases"] == []
        assert is_binary(entry["description"]) and entry["description"] != ""
      end

      # Issue credential with ONLY draft_book-document_label_bind + draft_book-show_document (NO native bind key)
      %{"token" => book_bind_token, "credential" => cred} =
        conn
        |> put_req_header("content-type", "application/json")
        |> post(
          @management,
          JSON.encode!(%{
            actor_id: agent.id,
            catalog_version: catalog["catalog_version"],
            capability_keys: [
              "tool:draft_book-show_document",
              "tool:document-show",
              "permission:draft_book-document_label_bind"
            ]
          })
        )
        |> json_response(201)

      refute "tool:document-bind_label" in cred["capability_keys"]

      # Shared document-bind_label tool becomes visible, NOT document-unbind_label
      assert tool_names(book_bind_token) == [
               "document-bind_label",
               "document-show",
               "draft_book-show_document"
             ]

      # Create a DraftBook doc and a native doc
      {:ok, book} = Reviews.create_review(%{title: "MCP Book"})
      web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}

      {:ok, item} =
        Reviews.DraftBook.create(web, book.id, %{"title" => "Candidate", "markdown" => "Body"})

      {:ok, native_doc} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Native Doc",
          "markdown" => "Native body"
        })

      # Allowed on DraftBook's content_document_id
      bind_ok =
        call_tool(book_bind_token, "document-bind_label", %{
          "document_id" => item.document_id,
          "label_id" => selected.id
        })

      refute bind_ok["result"]["isError"]
      assert tool_json(bind_ok)["id"] == selected.id

      # Refused on independent native document (no native tool:document-bind_label synthesized!)
      bind_native =
        call_tool(book_bind_token, "document-bind_label", %{
          "document_id" => native_doc.id,
          "label_id" => selected.id
        })

      assert bind_native["result"]["isError"] == true
      assert tool_json(bind_native)["code"] == "forbidden"
    end

    test "unpublishing shared tool:document-bind_label makes writable=false and hides tool even with domain permission",
         %{owner: owner, agent: agent} do
      start_supervised!({ResourceReleaseFixtureServer, unpublished: ["tool:document-bind_label"]})

      {:ok, book} = Reviews.create_review(%{title: "Unpub Book"})
      web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}

      {:ok, item} =
        Reviews.DraftBook.create(web, book.id, %{"title" => "Item", "markdown" => "Body"})

      {:ok, _cred, token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:draft_book-show_document",
          "tool:document-get_labels",
          "permission:draft_book-document_label_bind"
        ])

      server = ResourceReleaseFixtureServer.server(unpublished: ["tool:document-bind_label"])
      catalog = Capabilities.catalog(server)
      refute Enum.any?(catalog.tools, &(&1.key == "tool:document-bind_label"))

      published =
        MapSet.new(catalog.tools ++ catalog.resource_templates ++ catalog.permissions, & &1.key)

      {:ok, grant} = MCPCredentials.authenticate(token)
      caller = {:mcp, agent.id, grant.credential_id, published}

      assert {:ok, %{writable: false, labels: []}} =
               Labels.read_document(caller, item.document_id)

      # Verify FixtureEndpoint with All still works as baseline
      assert is_list(tool_names(token, FixtureEndpoint))
    end
  end

  describe "document-get_labels, document-show/resource, document-list, and draft_book-list_documents" do
    test "draft_book-list_documents and rinto://draft_book/{id} enforce 3-state content_labels_status, filter gate, and pagination",
         %{
           owner: owner,
           agent: agent,
           selected: selected,
           shortlist: shortlist,
           rejected: rejected
         } do
      {:ok, book} = Reviews.create_review(%{title: "Selection Book"})
      web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}

      {:ok, d1} =
        Reviews.DraftBook.create(web, book.id, %{"title" => "Option A", "markdown" => "First"})

      {:ok, d2} =
        Reviews.DraftBook.create(web, book.id, %{"title" => "Option B", "markdown" => "Second"})

      {:ok, d3} =
        Reviews.DraftBook.create(web, book.id, %{"title" => "Option C", "markdown" => "Third"})

      {:ok, _} = Labels.bind_document(web, d1.document_id, selected.id)
      {:ok, _} = Labels.bind_document(web, d1.document_id, shortlist.id)
      {:ok, _} = Labels.bind_document(web, d2.document_id, selected.id)
      {:ok, _} = Labels.bind_document(web, d3.document_id, rejected.id)

      # Token WITHOUT tool:document-get_labels
      {:ok, _, no_label_token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:draft_book-list_documents",
          "resource_template:rinto://draft_book/{id}"
        ])

      # Omitted include_labels without tool:document-get_labels -> unauthorized, omits content_labels
      res_unauth =
        call_tool(no_label_token, "draft_book-list_documents", %{"draft_book_id" => book.id})
        |> tool_json()

      assert res_unauth["content_labels_status"] == "unauthorized"
      assert length(res_unauth["documents"]) == 3
      assert Enum.all?(res_unauth["documents"], &is_binary(&1["content_document_id"]))
      refute Enum.any?(res_unauth["documents"], &Map.has_key?(&1, "content_labels"))

      # Explicit include_labels: true without tool:document-get_labels -> forbidden!
      res_explicit_true =
        call_tool(no_label_token, "draft_book-list_documents", %{
          "draft_book_id" => book.id,
          "include_labels" => true
        })

      assert res_explicit_true["result"]["isError"] == true
      assert hd(res_explicit_true["result"]["content"])["text"] =~ "forbidden"

      # include_labels: false without tool:document-get_labels -> omitted
      res_omitted =
        call_tool(no_label_token, "draft_book-list_documents", %{
          "draft_book_id" => book.id,
          "include_labels" => false
        })
        |> tool_json()

      assert res_omitted["content_labels_status"] == "omitted"

      # CRITICAL: include_labels: false WITH label_ids without tool:document-get_labels -> forbidden!
      res_gate =
        call_tool(no_label_token, "draft_book-list_documents", %{
          "draft_book_id" => book.id,
          "include_labels" => false,
          "label_ids" => [selected.id]
        })

      assert res_gate["result"]["isError"] == true
      assert hd(res_gate["result"]["content"])["text"] =~ "forbidden"

      # rinto://draft_book/{id} without tool:document-get_labels -> unauthorized
      res_book_unauth = read_resource(no_label_token, "rinto://draft_book/#{book.id}")
      assert res_book_unauth["content_labels_status"] == "unauthorized"
      refute Enum.any?(res_book_unauth["documents"], &Map.has_key?(&1, "content_labels"))

      # Token WITH tool:document-get_labels
      {:ok, _, full_token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:draft_book-list_documents",
          "tool:document-get_labels",
          "resource_template:rinto://draft_book/{id}"
        ])

      # Filter any + limit=1 pagination
      page1 =
        call_tool(full_token, "draft_book-list_documents", %{
          "draft_book_id" => book.id,
          "label_ids" => [selected.id],
          "label_match" => "any",
          "limit" => 1
        })
        |> tool_json()

      assert page1["content_labels_status"] == "included"
      assert [first_item] = page1["documents"]
      assert first_item["id"] == d1.id
      assert is_binary(page1["next_cursor"])

      page2 =
        call_tool(full_token, "draft_book-list_documents", %{
          "draft_book_id" => book.id,
          "label_ids" => [selected.id],
          "label_match" => "any",
          "limit" => 1,
          "cursor" => page1["next_cursor"]
        })
        |> tool_json()

      assert [second_item] = page2["documents"]
      assert second_item["id"] == d2.id
      assert page2["next_cursor"] == nil

      # Reusing cursor with different query -> bad_request
      tampered =
        call_tool(full_token, "draft_book-list_documents", %{
          "draft_book_id" => book.id,
          "label_ids" => [shortlist.id],
          "limit" => 1,
          "cursor" => page1["next_cursor"]
        })

      assert tampered["result"]["isError"] == true
      assert hd(tampered["result"]["content"])["text"] =~ "bad_request"

      # rinto://draft_book/{id} WITH tool:document-get_labels -> included
      res_book_full = read_resource(full_token, "rinto://draft_book/#{book.id}")
      assert res_book_full["content_labels_status"] == "included"
      assert Enum.all?(res_book_full["documents"], &is_list(&1["content_labels"]))

      # 50 distinct label_ids cursor stays well under 2048 bytes and continues cleanly on page 2
      fifty_ids = [selected.id | for(_ <- 1..49, do: UUIDv7.generate())]

      p50_1 =
        call_tool(full_token, "draft_book-list_documents", %{
          "draft_book_id" => book.id,
          "label_ids" => fifty_ids,
          "label_match" => "any",
          "limit" => 1
        })
        |> tool_json()

      assert is_binary(p50_1["next_cursor"])
      assert byte_size(p50_1["next_cursor"]) < 2048
      assert [%{"id" => p50_first_id}] = p50_1["documents"]
      assert p50_first_id == d1.id

      p50_2 =
        call_tool(full_token, "draft_book-list_documents", %{
          "draft_book_id" => book.id,
          "label_ids" => fifty_ids,
          "label_match" => "any",
          "limit" => 1,
          "cursor" => p50_1["next_cursor"]
        })
        |> tool_json()

      assert [%{"id" => p50_second_id}] = p50_2["documents"]
      assert p50_second_id == d2.id
      assert p50_2["next_cursor"] == nil

      # Default limit is 50 (75 docs -> 50 on page 1, 25 on page 2); oversized resource -> too large
      {:ok, big_book} = Reviews.create_review(%{title: "Big Book"})

      for i <- 1..75 do
        title = "Item #{String.pad_leading("#{i}", 2, "0")} " <> String.duplicate("x", 240)

        {:ok, _} =
          Reviews.DraftBook.create(web, big_book.id, %{"title" => title, "markdown" => "b"})
      end

      big_p1 =
        call_tool(no_label_token, "draft_book-list_documents", %{
          "draft_book_id" => big_book.id,
          "include_labels" => false
        })
        |> tool_json()

      assert length(big_p1["documents"]) == 50
      assert is_binary(big_p1["next_cursor"])

      big_p2 =
        call_tool(no_label_token, "draft_book-list_documents", %{
          "draft_book_id" => big_book.id,
          "include_labels" => false,
          "cursor" => big_p1["next_cursor"]
        })
        |> tool_json()

      assert length(big_p2["documents"]) == 25
      assert big_p2["next_cursor"] == nil

      # Template-only token on oversized draft_book returns structured content_result_too_large
      {:ok, _, book_tpl_only} =
        MCPHelpers.issue(owner, agent.id, ["resource_template:rinto://draft_book/{id}"])

      assert tool_names(book_tpl_only) == []

      oversized =
        mcp_call(RintoPMOWeb.Endpoint, book_tpl_only, "resources/read", %{
          "uri" => "rinto://draft_book/#{big_book.id}"
        })

      assert %{"error" => %{"code" => -32_602, "message" => msg, "data" => data}} = oversized
      details = get_in(data, ["fastestmcp", "details"]) || data
      assert details["code"] == "content_result_too_large"
      refute msg =~ "page=content"
      refute Map.has_key?(details, "page")

      # document-get_labels returns real labels and writable: false (no bind permission)
      lbls =
        call_tool(full_token, "document-get_labels", %{"document_id" => d1.document_id})
        |> tool_json()

      assert lbls["document_id"] == d1.document_id
      assert lbls["writable"] == false
      assert MapSet.new(lbls["labels"], & &1["id"]) == MapSet.new([selected.id, shortlist.id])
    end

    test "document-list enforces tool:document-get_labels only when label_ids is supplied, and document-show reveals archived labels when granted",
         %{owner: owner, agent: agent, selected: selected} do
      {:ok, d1} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Doc Alpha",
          "markdown" => "Body A"
        })

      {:ok, d2} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Doc Beta",
          "markdown" => "Body B"
        })

      web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}
      {:ok, _} = Labels.bind_document(web, d1.id, selected.id)
      {:ok, _} = Labels.bind_document(web, d2.id, selected.id)
      {:ok, _} = RintoPMO.Documents.archive_document(Repo.get!(Document, d2.id))

      {:ok, _, list_only_token} = MCPHelpers.issue(owner, agent.id, ["tool:document-list"])

      # Unfiltered document-list works without tool:document-get_labels
      unfiltered = call_tool(list_only_token, "document-list", %{}) |> tool_json()
      assert Enum.map(unfiltered["documents"], & &1["id"]) == [d1.id]

      # Filtered document-list without tool:document-get_labels -> forbidden
      filtered_err =
        call_tool(list_only_token, "document-list", %{"label_ids" => [selected.id]})

      assert filtered_err["result"]["isError"] == true
      assert hd(filtered_err["result"]["content"])["text"] =~ "forbidden"

      # Exact 2-key counterexample: list + get_labels without native object read -> forbidden
      {:ok, _, two_key_token} =
        MCPHelpers.issue(owner, agent.id, ["tool:document-list", "tool:document-get_labels"])

      two_key_err = call_tool(two_key_token, "document-list", %{"label_ids" => [selected.id]})
      assert two_key_err["result"]["isError"] == true
      assert hd(two_key_err["result"]["content"])["text"] =~ "forbidden"

      # With tool:document-get_labels + object read: filtered document-list works & archived show returns labels
      {:ok, cred_doc, full_doc_token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:document-list",
          "tool:document-show",
          "tool:document-get_labels",
          "resource_template:rinto://document/{id}"
        ])

      filtered_ok =
        call_tool(full_doc_token, "document-list", %{"label_ids" => [selected.id]}) |> tool_json()

      assert Enum.map(filtered_ok["documents"], & &1["id"]) == [d1.id]

      archived_show =
        call_tool(full_doc_token, "document-show", %{"document_id" => d2.id}) |> tool_json()

      assert Enum.map(archived_show["labels"], & &1["id"]) == [selected.id]
      refute Map.has_key?(archived_show, "labels_status")

      # Mid-read entrypoint revocation: keep tool:document-get_labels, drop tool:document-show after read tx
      with_after_query(
        ~r/"document_labels"/i,
        fn ->
          Repo.update_all(
            from(c in Credential, where: c.id == ^cred_doc.id),
            set: [capability_keys: ["tool:document-get_labels"]]
          )
        end,
        fn ->
          revoked_show = call_tool(full_doc_token, "document-show", %{"document_id" => d2.id})
          assert revoked_show["result"]["isError"] == true
          assert hd(revoked_show["result"]["content"])["text"] =~ "forbidden"
        end
      )

      # Mid-read template revocation on standard native doc: keep tool:document-get_labels, drop rinto://document/{id}
      {:ok, cred_tpl, tpl_token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:document-get_labels",
          "resource_template:rinto://document/{id}"
        ])

      with_after_query(
        ~r/"document_labels"/i,
        fn ->
          Repo.update_all(
            from(c in Credential, where: c.id == ^cred_tpl.id),
            set: [capability_keys: ["tool:document-get_labels"]]
          )
        end,
        fn ->
          revoked_tpl =
            mcp_call(RintoPMOWeb.Endpoint, tpl_token, "resources/read", %{
              "uri" => "rinto://document/#{d1.id}"
            })

          assert %{"error" => %{"message" => "Resource unavailable"}} = revoked_tpl
        end
      )

      # Mid-read revocation outside draft_book snapshot: drop tool:document-get_labels after snapshot
      {:ok, book_race} = Reviews.create_review(%{title: "Race Book"})

      {:ok, _} =
        Reviews.DraftBook.create(web, book_race.id, %{"title" => "R1", "markdown" => "b"})

      {:ok, cred_book, book_race_token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:draft_book-list_documents",
          "tool:document-get_labels"
        ])

      with_after_query(
        ~r/"document_labels"/i,
        fn ->
          Repo.update_all(
            from(c in Credential, where: c.id == ^cred_book.id),
            set: [capability_keys: ["tool:draft_book-list_documents"]]
          )
        end,
        fn ->
          revoked_dir =
            call_tool(book_race_token, "draft_book-list_documents", %{
              "draft_book_id" => book_race.id,
              "include_labels" => true
            })

          assert revoked_dir["result"]["isError"] == true
          assert hd(revoked_dir["result"]["content"])["text"] =~ "forbidden"
        end
      )
    end
  end

  describe "Case MCP original credential lock and post-commit recheck" do
    test "missing MCP caller rejects with unauthorized (never falls back to Web) and original credential revocation beats sibling active credential",
         %{owner: owner, agent: agent} do
      # Missing caller on :mcp surface MUST NOT fall back to Web
      bare_mcp = Access.mcp(agent, ["tool:case-register", "tool:case-update"])

      assert {:error, :unauthorized} =
               Content.register(bare_mcp, %{
                 "request_id" => UUIDv7.generate(),
                 "title" => "No Caller",
                 "markdown" => "Must fail"
               })

      assert {:error, :unauthorized} =
               Content.update(bare_mcp, UUIDv7.generate(), %{
                 "base_revision_id" => UUIDv7.generate(),
                 "title" => "No Caller Update"
               })

      # Issue TWO credentials for the SAME agent
      {:ok, cred_a, token_a} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:case-register",
          "tool:case-update",
          "tool:case-show",
          "tool:case-list",
          "tool:case-list_revisions",
          "tool:case-get_revision"
        ])

      {:ok, _cred_b, _token_b} =
        MCPHelpers.issue(owner, agent.id, ["tool:case-register", "tool:case-update"])

      req_id = UUIDv7.generate()
      reg_args = %{"request_id" => req_id, "title" => "MCP Case", "markdown" => "Initial body"}

      # Register over MCP -> returns content_document_id
      created = call_tool(token_a, "case-register", reg_args) |> tool_json()
      assert is_binary(created["id"])
      assert is_binary(created["content_document_id"])
      assert created["replayed"] == false

      # case-show, case-list_revisions, case-get_revision include content_document_id; case-list does NOT
      shown = call_tool(token_a, "case-show", %{"id" => created["id"]}) |> tool_json()
      assert shown["content_document_id"] == created["content_document_id"]

      revs = call_tool(token_a, "case-list_revisions", %{"id" => created["id"]}) |> tool_json()
      assert hd(revs["items"])["content_document_id"] == created["content_document_id"]

      rev =
        call_tool(token_a, "case-get_revision", %{
          "id" => created["id"],
          "revision_id" => created["revision_id"]
        })
        |> tool_json()

      assert rev["content_document_id"] == created["content_document_id"]

      listed = call_tool(token_a, "case-list", %{}) |> tool_json()
      refute Enum.any?(listed["items"], &Map.has_key?(&1, "content_document_id"))
      refute Enum.any?(listed["items"], &Map.has_key?(&1, "document_id"))

      # case-update returns content_document_id (changed: true & changed: false)
      updated =
        call_tool(token_a, "case-update", %{
          "id" => created["id"],
          "base_revision_id" => created["revision_id"],
          "title" => "MCP Case v2"
        })
        |> tool_json()

      assert updated["content_document_id"] == created["content_document_id"]
      assert updated["changed"] == true

      unchanged =
        call_tool(token_a, "case-update", %{
          "id" => created["id"],
          "base_revision_id" => updated["revision_id"],
          "title" => "MCP Case v2"
        })
        |> tool_json()

      assert unchanged["content_document_id"] == created["content_document_id"]
      assert unchanged["changed"] == false

      # Revoke cred_a while cred_b remains active: replay & update via cred_a's Access MUST fail closed
      assert :ok = MCPCredentials.revoke(owner, cred_a.id)

      server = All.server([])
      catalog = Capabilities.catalog(server)
      published = MapSet.new(catalog.tools ++ catalog.resource_templates, & &1.key)
      revoked_caller = {:mcp, agent.id, cred_a.id, published}

      revoked_access =
        Access.mcp(agent, ["tool:case-register", "tool:case-update"], revoked_caller)

      assert {:error, :unauthorized} = Content.register(revoked_access, reg_args)

      assert {:error, :unauthorized} =
               Content.update(revoked_access, created["id"], %{
                 "base_revision_id" => updated["revision_id"],
                 "title" => "Should Fail"
               })
    end

    test "Fact/Habit history projections include content_document_id at both top-level and revisions[], and real Case MCP revocation races enforce committed vs forbidden",
         %{owner: owner, agent: agent} do
      server = All.server([])
      catalog = Capabilities.catalog(server)
      published = MapSet.new(catalog.tools ++ catalog.resource_templates, & &1.key)

      {:ok, _f_cred, f_token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:fact-register",
          "tool:fact-propose_correction",
          "tool:fact-show",
          "tool:fact-list",
          "resource_template:rinto://fact/{id}",
          "tool:habit-register",
          "tool:habit-show",
          "resource_template:rinto://habit/{id}"
        ])

      reg_f =
        call_tool(f_token, "fact-register", %{
          "request_id" => "f-reg-1",
          "title" => "Fact A",
          "markdown" => "Body A"
        })
        |> tool_json()

      fact = Repo.get!(Fact, reg_f["id"])
      assert reg_f["content_document_id"] == fact.document_id

      # Pending-only: include_revisions=true and page=history have top-level + revisions[] content_document_id
      pending_hist =
        call_tool(f_token, "fact-show", %{"id" => fact.id, "include_revisions" => true})
        |> tool_json()

      assert pending_hist["content_document_id"] == fact.document_id
      assert [%{"content_document_id" => pend_doc_id}] = pending_hist["revisions"]
      assert pend_doc_id == fact.document_id

      pending_page =
        call_tool(f_token, "fact-show", %{
          "id" => fact.id,
          "include_revisions" => true,
          "page" => "history"
        })
        |> tool_json()

      assert pending_page["content_document_id"] == fact.document_id
      assert [%{"content_document_id" => pend_page_doc}] = pending_page["revisions"]
      assert pend_page_doc == fact.document_id

      # Confirm A, propose pending B: default returns A; history has top-level + revisions[] content_document_id
      {:ok, _} =
        Facts.confirm(
          %{
            id: fact.id,
            revision_id: reg_f["revision_id"],
            expected_current_revision_id: nil
          },
          %{actor_id: owner.id, channel: "test"}
        )

      prop_b =
        call_tool(f_token, "fact-propose_correction", %{
          "id" => fact.id,
          "base_revision_id" => reg_f["revision_id"],
          "expected_pending_revision_id" => nil,
          "request_id" => "f-prop-b",
          "title" => "Fact B Pending",
          "markdown" => "Pending Body B"
        })
        |> tool_json()

      assert prop_b["content_document_id"] == fact.document_id

      shown_f = call_tool(f_token, "fact-show", %{"id" => fact.id}) |> tool_json()
      assert shown_f["revision_id"] == reg_f["revision_id"]
      assert shown_f["title"] == "Fact A"
      assert shown_f["content_document_id"] == fact.document_id

      for res <- [
            call_tool(f_token, "fact-show", %{"id" => fact.id, "include_revisions" => true})
            |> tool_json(),
            read_resource(f_token, "rinto://fact/#{fact.id}?include_revisions=true"),
            call_tool(f_token, "fact-show", %{
              "id" => fact.id,
              "include_revisions" => true,
              "page" => "history"
            })
            |> tool_json(),
            read_resource(f_token, "rinto://fact/#{fact.id}?include_revisions=true&page=history")
          ] do
        assert res["content_document_id"] == fact.document_id
        assert length(res["revisions"]) == 2
        assert Enum.all?(res["revisions"], &(&1["content_document_id"] == fact.document_id))
      end

      # Habit pending-only resource template also exposes top-level + revisions[] content_document_id
      reg_h =
        call_tool(f_token, "habit-register", %{
          "request_id" => "h-reg-1",
          "title" => "Habit A",
          "markdown" => "Habit Body"
        })
        |> tool_json()

      h_hist = read_resource(f_token, "rinto://habit/#{reg_h["id"]}?include_revisions=true")
      assert h_hist["content_document_id"] == reg_h["content_document_id"]
      assert [%{"content_document_id" => h_rev_doc}] = h_hist["revisions"]
      assert h_rev_doc == reg_h["content_document_id"]

      # Real Case MCP register/replay/update post-commit revocation races (through Content.register & Content.update!)
      {:ok, cred_reg_create, _} = MCPHelpers.issue(owner, agent.id, ["tool:case-register"])

      access_reg_create =
        Access.mcp(
          agent,
          ["tool:case-register"],
          {:mcp, agent.id, cred_reg_create.id, published}
        )

      rid_race = UUIDv7.generate()
      reg_payload = %{"request_id" => rid_race, "title" => "Race Case", "markdown" => "Body"}

      # 1. First real Content.register commits, cred revoked before post-commit recheck -> committed
      with_after_query(
        ~r/"cases"/i,
        fn -> revoke_cred!(cred_reg_create.id, owner.id) end,
        fn ->
          assert {:ok, %{result: "committed"}} == Content.register(access_reg_create, reg_payload)
        end
      )

      # Verify Case really persisted
      live_case = Repo.one!(from(c in Case, order_by: [desc: c.inserted_at], limit: 1))

      # 2. Real Content.register idempotent replay + revocation before post-commit recheck -> forbidden (NOT committed!)
      {:ok, cred_reg_replay, _} = MCPHelpers.issue(owner, agent.id, ["tool:case-register"])

      access_reg_replay =
        Access.mcp(
          agent,
          ["tool:case-register"],
          {:mcp, agent.id, cred_reg_replay.id, published}
        )

      with_after_query(
        ~r/"knowledge_requests"/i,
        fn -> revoke_cred!(cred_reg_replay.id, owner.id) end,
        fn ->
          assert {:error, :forbidden} == Content.register(access_reg_replay, reg_payload)
        end
      )

      # 3. Real Content.update (changed: true) + revocation before post-commit recheck -> committed (no details!)
      {:ok, head_rev} = Content.head(live_case.document_id)
      {:ok, cred_upd_changed, _} = MCPHelpers.issue(owner, agent.id, ["tool:case-update"])

      access_upd_changed =
        Access.mcp(
          agent,
          ["tool:case-update"],
          {:mcp, agent.id, cred_upd_changed.id, published}
        )

      with_after_query(
        ~r/"cases"/i,
        fn -> revoke_cred!(cred_upd_changed.id, owner.id) end,
        fn ->
          assert {:ok, %{result: "committed"}} ==
                   Content.update(access_upd_changed, live_case.id, %{
                     "base_revision_id" => head_rev.id,
                     "title" => "Race Case v2"
                   })
        end
      )

      # 4. Real Content.update (changed: false) + revocation before post-commit recheck -> forbidden (NOT committed!)
      {:ok, head_rev2} = Content.head(live_case.document_id)
      assert head_rev2.id != head_rev.id
      {:ok, cred_upd_unchanged, _} = MCPHelpers.issue(owner, agent.id, ["tool:case-update"])

      access_upd_unchanged =
        Access.mcp(
          agent,
          ["tool:case-update"],
          {:mcp, agent.id, cred_upd_unchanged.id, published}
        )

      with_after_query(
        ~r/"cases"/i,
        fn -> revoke_cred!(cred_upd_unchanged.id, owner.id) end,
        fn ->
          assert {:error, :forbidden} ==
                   Content.update(access_upd_unchanged, live_case.id, %{
                     "base_revision_id" => head_rev2.id,
                     "title" => "Race Case v2"
                   })
        end
      )

      assert is_struct(Repo.get!(Requirements.Requirement, insert(:requirement).id))
      assert is_binary(Manuscripts.__info__(:module) |> Atom.to_string())
    end
  end

  defp revoke_cred!(cred_id, revoker_id) do
    Repo.update_all(
      from(c in Credential, where: c.id == ^cred_id),
      set: [digest: nil, revoked_at: DateTime.utc_now(), revoked_by_id: revoker_id]
    )
  end

  defp with_after_query(pattern, action, fun) do
    id = "rinto81-after-query-#{System.unique_integer([:positive])}"
    fired = :atomics.new(1, [])

    :ok =
      :telemetry.attach(
        id,
        [:rinto_pmo, :repo, :query],
        fn _event, _meas, %{query: query}, _cfg ->
          if is_binary(query) and Regex.match?(pattern, query) and
               :atomics.compare_exchange(fired, 1, 0, 1) == :ok do
            action.()
          end
        end,
        nil
      )

    try do
      result = fun.()
      assert :atomics.get(fired, 1) == 1
      result
    after
      :telemetry.detach(id)
    end
  end
end
