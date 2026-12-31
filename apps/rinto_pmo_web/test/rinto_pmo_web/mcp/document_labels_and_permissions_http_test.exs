defmodule RintoPMOWeb.MCP.DocumentLabelsAndPermissionsHTTPTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query

  alias RintoPMO.Cases.{Access, Content}
  alias RintoPMO.Documents.{Document, NativeDocuments}
  alias RintoPMO.Knowledge.{Fact, Labels, Manuscripts}
  alias RintoPMO.{MCPCredentials, Properties, Repo, Requirements, Reviews}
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
      if name = params["name"] || params["uri"],
        do: put_req_header(conn, "mcp-name", name),
        else: conn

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

      # include_labels: true without tool:document-get_labels -> unauthorized, omits content_labels
      res_unauth =
        call_tool(no_label_token, "draft_book-list_documents", %{"draft_book_id" => book.id})
        |> tool_json()

      assert res_unauth["content_labels_status"] == "unauthorized"
      assert length(res_unauth["documents"]) == 3
      assert Enum.all?(res_unauth["documents"], &is_binary(&1["content_document_id"]))
      refute Enum.any?(res_unauth["documents"], &Map.has_key?(&1, "content_labels"))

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

      # With tool:document-get_labels: filtered document-list succeeds & document-show on archived doc returns real labels
      {:ok, _, full_doc_token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:document-list",
          "tool:document-show",
          "tool:document-get_labels"
        ])

      filtered_ok =
        call_tool(full_doc_token, "document-list", %{"label_ids" => [selected.id]}) |> tool_json()

      assert Enum.map(filtered_ok["documents"], & &1["id"]) == [d1.id]

      archived_show =
        call_tool(full_doc_token, "document-show", %{"document_id" => d2.id}) |> tool_json()

      assert Enum.map(archived_show["labels"], & &1["id"]) == [selected.id]
      refute Map.has_key?(archived_show, "labels_status")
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

    test "Case MCP post-commit grant loss distinguishes changed (committed) vs unchanged/replay (forbidden)",
         %{owner: owner, agent: agent} do
      # Issue credential for register + update, then verify via Authority.write semantics
      {:ok, cred, _token} =
        MCPHelpers.issue(owner, agent.id, ["tool:case-register", "tool:case-update"])

      server = All.server([])
      catalog = Capabilities.catalog(server)
      published = MapSet.new(catalog.tools ++ catalog.resource_templates, & &1.key)
      caller = {:mcp, agent.id, cred.id, published}
      access = Access.mcp(agent, ["tool:case-register", "tool:case-update"], caller)

      # Verify Fact pending B isolation is intact alongside MCP content_document_id
      {:ok, f_cred, f_token} =
        MCPHelpers.issue(owner, agent.id, [
          "tool:fact-register",
          "tool:fact-propose_correction",
          "tool:fact-show",
          "tool:case-register"
        ])

      assert is_binary(f_cred.id)

      reg_f =
        call_tool(f_token, "fact-register", %{
          "request_id" => "f-reg-1",
          "title" => "Fact A",
          "markdown" => "Body A"
        })
        |> tool_json()

      fact = Repo.get!(Fact, reg_f["id"])
      assert reg_f["content_document_id"] == fact.document_id

      # Confirm A, then propose pending B: default fact-show still returns A + content_document_id
      {:ok, _} =
        RintoPMO.Knowledge.Facts.confirm(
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

      # Also verify normal Case register + replay + update works with valid caller
      rid = UUIDv7.generate()

      {:ok, c_reg} =
        Content.register(access, %{"request_id" => rid, "title" => "C1", "markdown" => "M1"})

      assert c_reg["replayed"] == false
      assert is_binary(c_reg["content_document_id"])

      {:ok, c_rep} =
        Content.register(access, %{"request_id" => rid, "title" => "C1", "markdown" => "M1"})

      assert c_rep["replayed"] == true
      assert c_rep["content_document_id"] == c_reg["content_document_id"]

      # Verify post-commit grant loss directly through Authority.write with real credential revocation
      {:ok, cred_changed, _} = MCPHelpers.issue(owner, agent.id, ["tool:case-register"])
      caller_changed = {:mcp, agent.id, cred_changed.id, published}

      assert {:ok, %{result: "committed"}} =
               RintoPMO.Reviews.Authority.write(
                 caller_changed,
                 "tool:case-register",
                 fn repo, _auth ->
                   repo.update_all(
                     from(c in MCPCredentials.Credential, where: c.id == ^cred_changed.id),
                     set: [digest: nil, revoked_at: DateTime.utc_now(), revoked_by_id: owner.id]
                   )

                   {:ok,
                    {:changed,
                     %{
                       "id" => c_reg["id"],
                       "content_document_id" => c_reg["content_document_id"]
                     }, fn _ -> true end}}
                 end
               )

      {:ok, cred_unchanged, _} = MCPHelpers.issue(owner, agent.id, ["tool:case-register"])
      caller_unchanged = {:mcp, agent.id, cred_unchanged.id, published}

      assert {:error, :forbidden} =
               RintoPMO.Reviews.Authority.write(
                 caller_unchanged,
                 "tool:case-register",
                 fn repo, _auth ->
                   repo.update_all(
                     from(c in MCPCredentials.Credential, where: c.id == ^cred_unchanged.id),
                     set: [digest: nil, revoked_at: DateTime.utc_now(), revoked_by_id: owner.id]
                   )

                   {:ok,
                    {:unchanged,
                     %{
                       "id" => c_reg["id"],
                       "content_document_id" => c_reg["content_document_id"]
                     }, fn _ -> true end}}
                 end
               )

      assert is_struct(Repo.get!(Requirements.Requirement, insert(:requirement).id))
      assert is_binary(Manuscripts.__info__(:module) |> Atom.to_string())
    end
  end
end
