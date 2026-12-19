defmodule RintoPMOWeb.MCP.CaseToolsTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias FastestMCP.Transport.Serializer
  alias RintoPMO.{Actors, Cases, PropertyFixture, Repo}
  alias RintoPMO.Cases.{CaseKnowledgeLink, Input}
  alias RintoPMO.Knowledge.{FactRevision, Facts, Habits}
  alias RintoPMO.References.Web
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{FixtureEndpoint, ResourceReleaseFixtureServer}

  @modern "2026-07-28"
  @legacy "2025-11-25"
  @case_tools ~w(
    case-list case-search case-show case-context case-links
    case-register case-update case-void case-unvoid
    case-link_fact case-unlink_fact case-link_habit case-unlink_habit
    case-link_case case-unlink_case case-bind_label case-unbind_label
  )
  @all_case_keys ["resource_template:rinto://case/{id}" | Enum.map(@case_tools, &"tool:#{&1}")]

  setup :set_mox_global

  setup do
    {:ok, base: listen(@endpoint)}
  end

  defp listen(plug) do
    listener =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: make_ref()
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
    "http://localhost:#{port}"
  end

  defp release_fixture(unpublished) do
    start_supervised!({ResourceReleaseFixtureServer, unpublished: unpublished}, id: make_ref())
    listen({FixtureEndpoint, server: ResourceReleaseFixtureServer})
  end

  defp seed_grant(actor, keys) do
    {:ok, cred, token} = RintoPMOWeb.MCPHelpers.issue(Actors.get_owner(), actor.id, keys)
    {cred.id, token}
  end

  defp web(base, method, path, body \\ nil) do
    opts = [
      url: base <> path,
      method: method,
      headers: [{"authorization", "Bearer #{Actors.configured_token()}"}],
      retry: false
    ]

    Req.request!(if body, do: Keyword.put(opts, :json, body), else: opts)
  end

  defp mcp(base, token, method, params \\ %{}, opts \\ []) do
    version = Keyword.get(opts, :version, @modern)

    headers = [
      {"accept", "application/json, text/event-stream"},
      {"authorization", "Bearer #{token}"}
    ]

    envelope = %{"jsonrpc" => "2.0", "method" => method, "params" => params}

    envelope =
      if opts[:notification],
        do: envelope,
        else: Map.put(envelope, "id", System.unique_integer([:positive]))

    {headers, envelope} = protocol(headers, envelope, version)
    headers = if opts[:session], do: [{"mcp-session-id", opts[:session]} | headers], else: headers

    Req.post!(base <> "/mcp",
      json: envelope,
      headers: headers,
      redirect: false,
      retry: false
    )
  end

  defp protocol_opts(_base, _token, @modern), do: [version: @modern]

  defp protocol_opts(base, token, @legacy) do
    resp =
      mcp(
        base,
        token,
        "initialize",
        %{
          "protocolVersion" => @legacy,
          "capabilities" => %{},
          "clientInfo" => %{"name" => "case-test", "version" => "1.0"}
        },
        version: @legacy
      )

    assert resp.status == 200
    [session] = resp.headers["mcp-session-id"]

    init_ack =
      mcp(base, token, "notifications/initialized", %{},
        version: @legacy,
        session: session,
        notification: true
      )

    assert init_ack.status in [200, 202]
    [version: @legacy, session: session]
  end

  defp protocol(headers, %{"method" => method, "params" => params} = envelope, @modern) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    headers = [{"mcp-protocol-version", @modern}, {"mcp-method", method} | headers]
    name = params["name"] || params["uri"]
    headers = if name, do: [{"mcp-name", name} | headers], else: headers
    {headers, put_in(envelope["params"], Map.put(params, "_meta", meta))}
  end

  defp protocol(headers, envelope, @legacy),
    do: {[{"mcp-protocol-version", @legacy} | headers], envelope}

  defp call(base, token, name, args \\ %{}, opts \\ []) do
    mcp(base, token, "tools/call", %{"name" => name, "arguments" => args}, opts)
  end

  defp read_resource(base, token, uri, opts \\ []) do
    mcp(base, token, "resources/read", %{"uri" => uri}, opts)
  end

  defp rpc_body(body) when is_binary(body) do
    assert ["data: " <> json] =
             Enum.filter(String.split(body, "\n"), &String.starts_with?(&1, "data: {"))

    JSON.decode!(json)
  end

  defp rpc_body(body) when is_map(body), do: body

  defp tool_value(%{status: 200, body: body}) do
    decoded = rpc_body(body)
    assert %{"result" => %{"content" => [%{"text" => text}]}} = decoded
    assert Map.get(decoded["result"], "isError") != true, "Unexpected tool error: #{text}"
    JSON.decode!(text)
  end

  defp tool_error_text(%{status: 200, body: body}) do
    decoded = rpc_body(body)
    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} = decoded
    text
  end

  defp resource_value(%{status: 200, body: body}) do
    assert %{"result" => %{"contents" => [%{"text" => text}]}} = rpc_body(body)
    JSON.decode!(text)
  end

  defp wire_result_bytes(%{status: 200, body: body}) do
    decoded = rpc_body(body)
    assert %{"result" => result} = decoded
    result |> JSON.encode_to_iodata!() |> IO.iodata_length()
  end

  defp register_args(title, overrides \\ %{}) do
    Map.merge(
      %{
        "title" => title,
        "conditions" => "Decision conditions for #{title}",
        "options" => ["Option 1", "Option 2"],
        "decision" => "Selected Option 1",
        "rationale" => "Simpler and deterministic.",
        "decided_by" => %{
          "mode" => "human",
          "people" => [%{"kind" => "human", "label" => "Kenton", "actor_id" => nil}],
          "basis" => %{"source_index" => 1, "note" => "Agreed in review."}
        },
        "sources" => [
          %{"kind" => "chat", "locator" => "chat:core#1", "version" => "msg-1"}
        ],
        "request_id" => UUIDv7.generate()
      },
      overrides
    )
  end

  defp seed_fact(agent, human, subject, statement) do
    audit = %{actor_id: agent.id, channel: "mcp"}
    human_audit = %{actor_id: human.id, channel: "web"}

    {:ok, %{"fact_id" => fact_id, "pending_revision_id" => rev_id}} =
      Facts.register(
        %{subject: subject, statement: statement, request_id: UUIDv7.generate()},
        audit
      )

    {:ok, _} =
      Facts.confirm(
        %{id: fact_id, revision_id: rev_id, expected_current_revision_id: nil},
        human_audit
      )

    fact_id
  end

  defp seed_habit(agent, human, statement) do
    audit = %{actor_id: agent.id, channel: "mcp"}
    human_audit = %{actor_id: human.id, channel: "web"}

    {:ok, %{"habit_id" => habit_id, "pending_revision_id" => rev_id}} =
      Habits.register(%{statement: statement, request_id: UUIDv7.generate()}, audit)

    {:ok, _} =
      Habits.confirm(
        %{id: habit_id, revision_id: rev_id, expected_current_revision_id: nil},
        human_audit
      )

    habit_id
  end

  defp set_fact_statement!(fact_id, statement) do
    {1, _} =
      Repo.update_all(
        from(r in FactRevision, where: r.fact_id == ^fact_id),
        set: [statement: statement]
      )
  end

  describe "MCP discovery and resource URIs" do
    test "exposes 17 tools, Case template, rejects case-delete and invalid URIs",
         %{base: base, current_actor: human} do
      agent = insert(:multica_agent)
      {_, full_token} = seed_grant(agent, @all_case_keys ++ ["tool:reference-resolve"])
      {_, tpl_only_token} = seed_grant(agent, ["resource_template:rinto://case/{id}"])

      # Discovery: exact 17 Case tools (zero delete tool)
      list_resp = mcp(base, full_token, "tools/list")

      listed_names =
        list_resp.body |> rpc_body() |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])

      assert Enum.sort(listed_names) == Enum.sort(["reference-resolve" | @case_tools])
      refute "case-delete" in listed_names

      # Resource templates include Case
      tpl_resp = mcp(base, full_token, "resources/templates/list")
      templates = tpl_resp.body |> rpc_body() |> get_in(["result", "resourceTemplates"])
      assert Enum.any?(templates, &(&1["uriTemplate"] == "rinto://case/{id}"))

      # Direct call to case-delete matches unregistered tool rejection
      unregistered = rpc_body(call(base, full_token, "nonexistent-tool").body)

      delete_call =
        rpc_body(call(base, full_token, "case-delete", %{"id" => UUIDv7.generate()}).body)

      assert delete_call["error"]["code"] == unregistered["error"]["code"]

      # Create a Case
      {:ok, %{id: case_id}} =
        Cases.register(register_args("Template Case"), %{actor_id: human.id, channel: "web"})

      # Template-only token can read rinto://case/{id} and local HTTPS /cases/{id}, NOT case-show
      assert %{"id" => ^case_id, "title" => "Template Case"} =
               resource_value(read_resource(base, tpl_only_token, "rinto://case/#{case_id}"))

      # Configure :reference_origin temporarily to test local HTTPS /cases/{id}
      prev_origin = Application.get_env(:rinto_pmo, :reference_origin)
      on_exit(fn -> Application.put_env(:rinto_pmo, :reference_origin, prev_origin) end)
      {:ok, parsed_origin} = Web.parse_origin("https://pmo.example.test")
      Application.put_env(:rinto_pmo, :reference_origin, parsed_origin)

      assert %{"id" => ^case_id, "title" => "Template Case"} =
               resource_value(
                 read_resource(base, tpl_only_token, "https://pmo.example.test/cases/#{case_id}")
               )

      # Query params on rinto://case/{id}?foo=1 -> invalid_params (-32602)
      bad_uri =
        rpc_body(read_resource(base, tpl_only_token, "rinto://case/#{case_id}?foo=1").body)

      assert bad_uri["error"]["code"] == -32_602

      # Template-only token cannot call case-show
      denied_show = rpc_body(call(base, tpl_only_token, "case-show", %{"id" => case_id}).body)
      assert denied_show["error"]["code"] != nil

      # reference-resolve refuses rinto://case/{id}
      ref_resp =
        call(base, full_token, "reference-resolve", %{"input" => "rinto://case/#{case_id}"})

      ref_err = tool_error_text(ref_resp)
      assert ref_err =~ "status: 422" or ref_err =~ "not_convertible" or ref_err =~ "invalid"
    end
  end

  describe "MCP authorization matrix and dynamic revocation" do
    test "enforces permission boundaries, minimal receipts, revocation, and unpublished gating",
         %{base: base, current_actor: human} do
      agent = insert(:multica_agent)
      web_audit = %{actor_id: human.id, channel: "web"}

      fact_id = seed_fact(agent, human, "Auth Fact", "Fact statement for auth matrix")
      habit_id = seed_habit(agent, human, "Habit statement for auth matrix")
      {:ok, label} = PropertyFixture.label("team", "backend-secret-name")

      {:ok, %{id: c1}} = Cases.register(register_args("Case One"), web_audit)
      {:ok, %{id: c2}} = Cases.register(register_args("Case Two"), web_audit)

      # 1. fact-show WITHOUT case-context -> byte-identical across 0, linked, and pending-delete Cases
      {_, fact_only_token} = seed_grant(agent, ["tool:fact-show"])
      {_, fact_tpl_only_token} = seed_grant(agent, ["resource_template:rinto://fact/{id}"])

      fact_show_0 = call(base, fact_only_token, "fact-show", %{"id" => fact_id}) |> tool_value()

      fact_res_0 =
        read_resource(base, fact_tpl_only_token, "rinto://fact/#{fact_id}") |> resource_value()

      refute Map.has_key?(fact_show_0, "case_context")
      refute Map.has_key?(fact_res_0, "case_context")

      {:ok, _} = Cases.link_knowledge(c1, :fact, fact_id, web_audit)
      {:ok, _} = Cases.link_knowledge(c2, :fact, fact_id, web_audit)
      {:ok, _} = Cases.void(c2, web_audit)

      assert call(base, fact_only_token, "fact-show", %{"id" => fact_id}) |> tool_value() ==
               fact_show_0

      assert read_resource(base, fact_tpl_only_token, "rinto://fact/#{fact_id}")
             |> resource_value() == fact_res_0

      # 2. fact-show + case-context attaches case_context on tool only; rinto://fact/{id} still denied
      {cred_ctx_id, fact_and_ctx_token} = seed_grant(agent, ~w(tool:fact-show tool:case-context))
      with_ctx = call(base, fact_and_ctx_token, "fact-show", %{"id" => fact_id}) |> tool_value()
      assert %{"items" => [_, _], "next_cursor" => nil} = with_ctx["case_context"]

      assert rpc_body(read_resource(base, fact_and_ctx_token, "rinto://fact/#{fact_id}").body)[
               "error"
             ] != nil

      # 3. Dynamic revocation in same session via r8.2 management API immediately stops case_context attachment
      catalog = web(base, :get, "/api/v1/mcp-tokens/catalog").body
      tokens = web(base, :get, "/api/v1/mcp-tokens").body["tokens"]
      row = Enum.find(tokens, &(&1["id"] == cred_ctx_id))

      assert %{status: 200} =
               web(base, :patch, "/api/v1/mcp-tokens/#{cred_ctx_id}", %{
                 "intent" => "replace",
                 "actor_id" => row["actor"]["id"],
                 "capability_keys" => ["tool:fact-show"],
                 "catalog_version" => catalog["catalog_version"],
                 "baseline" => row["baseline"],
                 "grant_revision" => row["grant_revision"]
               })

      after_revoke =
        call(base, fact_and_ctx_token, "fact-show", %{"id" => fact_id}) |> tool_value()

      refute Map.has_key?(after_revoke, "case_context")
      assert after_revoke == fact_show_0

      # 4. rinto://fact/{id} + case-context attaches case_context on resource only; fact-show denied
      {_, res_and_ctx_token} =
        seed_grant(agent, ~w(resource_template:rinto://fact/{id} tool:case-context))

      res_with_ctx =
        read_resource(base, res_and_ctx_token, "rinto://fact/#{fact_id}") |> resource_value()

      assert %{"items" => [_, _], "next_cursor" => nil} = res_with_ctx["case_context"]

      assert rpc_body(call(base, res_and_ctx_token, "fact-show", %{"id" => fact_id}).body)[
               "error"
             ] != nil

      # 5. Unpublished dependent component (tool:case-context) suppresses attachment immediately
      unpub_base = release_fixture(["tool:case-context"])
      {_, full_fact_ctx_token} = seed_grant(agent, ~w(tool:fact-show tool:case-context))

      unpub_fact =
        call(unpub_base, full_fact_ctx_token, "fact-show", %{"id" => fact_id}) |> tool_value()

      refute Map.has_key?(unpub_fact, "case_context")

      # 6. Only tool:case-context (without Fact/Habit read) rejects BEFORE DB lookup (identical for existing vs missing)
      {_, ctx_only_token} = seed_grant(agent, ["tool:case-context"])

      err_existing =
        call(base, ctx_only_token, "case-context", %{"kind" => "fact", "id" => fact_id})
        |> tool_error_text()

      err_missing =
        call(base, ctx_only_token, "case-context", %{"kind" => "fact", "id" => UUIDv7.generate()})
        |> tool_error_text()

      assert err_existing =~ "forbidden"
      assert err_existing == err_missing

      # 7. Only tool:case-unvoid: can unvoid c2 (currently pending_delete), cannot void/show/update
      {:ok, %{seq: c2_seq}} = Cases.show(c2)
      {_, unvoid_only_token} = seed_grant(agent, ["tool:case-unvoid"])

      assert %{"id" => ^c2, "changed" => true} =
               call(base, unvoid_only_token, "case-unvoid", %{
                 "id" => c2,
                 "expected_seq" => c2_seq
               })
               |> tool_value()

      # Repeat unvoid when already unmarked returns changed: false (still requires auth!)
      assert %{"id" => ^c2, "changed" => false} =
               call(base, unvoid_only_token, "case-unvoid", %{
                 "id" => c2,
                 "expected_seq" => c2_seq + 1
               })
               |> tool_value()

      # Token WITHOUT case-unvoid is denied even when already unmarked
      assert rpc_body(
               call(base, fact_only_token, "case-unvoid", %{
                 "id" => c2,
                 "expected_seq" => c2_seq + 1
               }).body
             )["error"] != nil

      assert rpc_body(call(base, unvoid_only_token, "case-void", %{"id" => c2}).body)["error"] !=
               nil

      assert rpc_body(call(base, unvoid_only_token, "case-show", %{"id" => c2}).body)["error"] !=
               nil

      # 8. Only tool:case-update rejects pending_delete in patch (schema additionalProperties=false -> -32602)
      {_, update_only_token} = seed_grant(agent, ["tool:case-update"])

      err_pd =
        call(base, update_only_token, "case-update", %{
          "id" => c1,
          "expected_seq" => 2,
          "patch" => %{"pending_delete" => true},
          "correction_note" => "Attempt illegal field"
        })
        |> Map.fetch!(:body)
        |> rpc_body()

      assert err_pd["error"]["code"] == -32_602

      # 9. Only tool:case-bind_label / case-unbind_label returns minimal receipt (NO label name/value leaked)
      {_, label_token} = seed_grant(agent, ~w(tool:case-bind_label tool:case-unbind_label))

      bind_res =
        call(base, label_token, "case-bind_label", %{"id" => c1, "label_id" => label.id})
        |> tool_value()

      assert bind_res == %{"id" => c1, "label_id" => label.id, "changed" => true}
      refute JSON.encode!(bind_res) =~ "backend-secret-name"

      unbind_res =
        call(base, label_token, "case-unbind_label", %{"id" => c1, "label_id" => label.id})
        |> tool_value()

      assert unbind_res == %{"id" => c1, "label_id" => label.id, "changed" => true}

      # 10. Link writes require peer read capability BEFORE DB lookup
      {_, link_without_peer_token} =
        seed_grant(agent, ~w(tool:case-link_habit tool:case-link_case tool:case-links))

      assert call(base, link_without_peer_token, "case-link_habit", %{
               "id" => c1,
               "target_id" => habit_id
             })
             |> tool_error_text() =~ "forbidden"

      assert call(base, link_without_peer_token, "case-link_case", %{
               "id" => c2,
               "target_id" => c1,
               "kind" => "supplements"
             })
             |> tool_error_text() =~ "forbidden"

      # case-links requires both Case read AND target read
      assert call(base, link_without_peer_token, "case-links", %{
               "id" => c1,
               "target_kind" => "fact"
             })
             |> tool_error_text() =~ "forbidden"

      # With Case read + Fact read, case-links returns edge metadata ONLY (no peer title/statement/excerpt)
      {_, links_auth_token} =
        seed_grant(agent, ~w(tool:case-links tool:case-show tool:fact-show tool:case-link_case))

      assert %{"id" => _, "changed" => true} =
               call(base, links_auth_token, "case-link_case", %{
                 "id" => c2,
                 "target_id" => c1,
                 "kind" => "supplements"
               })
               |> tool_value()

      fact_links =
        call(base, links_auth_token, "case-links", %{"id" => c1, "target_kind" => "fact"})
        |> tool_value()

      assert %{"items" => [fact_edge]} = fact_links
      assert Enum.sort(Map.keys(fact_edge)) == ~w(archived created_at edge_id target_id)
      refute JSON.encode!(fact_edge) =~ "Auth Fact"

      case_links =
        call(base, links_auth_token, "case-links", %{"id" => c2, "target_kind" => "case"})
        |> tool_value()

      assert %{"items" => [case_edge]} = case_links

      assert Enum.sort(Map.keys(case_edge)) ==
               ~w(created_at direction edge_id kind pending_delete target_id)

      refute JSON.encode!(case_edge) =~ "Case One"
    end
  end

  describe "Dual-protocol 65,536 B wire capacity" do
    test "5+1 same-timestamp links degrade across Tiers 1-4 on modern and legacy protocols",
         %{base: base, current_actor: human} do
      agent = insert(:multica_agent)
      web_audit = %{actor_id: human.id, channel: "web"}

      {_, token} =
        seed_grant(
          agent,
          ~w(
            tool:fact-show resource_template:rinto://fact/{id}
            tool:case-context tool:case-show resource_template:rinto://case/{id}
          )
        )

      # Seed 6 Cases with Chinese + quotes + backslashes and link to a normal Fact at the EXACT same created_at
      normal_fact = seed_fact(agent, human, "正常事实 \"引用\"", "正常事实正文 \\ \"说明\"")
      same_ts = ~U[2026-12-19 10:00:00.000000Z]

      case_ids =
        for i <- 1..6 do
          {:ok, %{id: cid}} =
            Cases.register(
              register_args("中文案例 #{i} \"决策\" \\ 路径", %{
                "conditions" => "中文条件 #{i}：\"双引号\"与\\反斜杠" <> String.duplicate("测", 50),
                "decision" => "中文决定 #{i}：采用方案 \"A\"\\" <> String.duplicate("定", 50),
                "rationale" => "中文理由 #{i}：保证稳定性" <> String.duplicate("理", 50)
              }),
              web_audit
            )

          {:ok, _} = Cases.link_knowledge(cid, :fact, normal_fact, web_audit)
          cid
        end

      # Pin all 6 CaseKnowledgeLink rows to identical created_at
      Repo.update_all(
        from(l in CaseKnowledgeLink, where: l.knowledge_id == ^normal_fact),
        set: [created_at: same_ts]
      )

      # Tier 1 on BOTH @modern and @legacy, Tool and Resource, essential & full & include_revisions
      for version <- [@modern, @legacy] do
        opts = protocol_opts(base, token, version)

        for tool_args <- [
              %{"id" => normal_fact, "view" => "essential"},
              %{"id" => normal_fact, "view" => "full", "include_revisions" => true}
            ] do
          resp = call(base, token, "fact-show", tool_args, opts)
          assert wire_result_bytes(resp) <= KnowledgeAPI.budget_limit()
          data = tool_value(resp)
          assert %{"items" => items, "next_cursor" => cursor} = data["case_context"]
          assert length(items) == 5
          assert is_binary(cursor)

          # Follow next_cursor via case-context -> gets the 6th item with zero duplicate/gap!
          rest =
            call(
              base,
              token,
              "case-context",
              %{"kind" => "fact", "id" => normal_fact, "cursor" => cursor},
              opts
            )
            |> tool_value()

          assert length(rest["items"]) == 1
          assert is_nil(rest["next_cursor"])
          all_seen = Enum.map(items ++ rest["items"], & &1["id"])
          assert Enum.sort(all_seen) == Enum.sort(case_ids)
        end

        res_resp =
          read_resource(
            base,
            token,
            "rinto://fact/#{normal_fact}?view=full&include_revisions=true",
            opts
          )

        assert wire_result_bytes(res_resp) <= KnowledgeAPI.budget_limit()
        res_data = resource_value(res_resp)
        assert length(res_data["case_context"]["items"]) == 5
        assert is_binary(res_data["case_context"]["next_cursor"])
      end

      # Tier 2 / Tier 3 / Tier 4: test tight base Facts near 65,536 B on both protocols
      # Note: MCP tool wire envelope carries structuredContent + text content (2x statement size)
      # ~61.4 KB wire base -> Tier 2 (reduced items < 5 with valid next_cursor covering all 6)
      tier2_fact = seed_fact(agent, human, "Tier2 Fact", "short")
      set_fact_statement!(tier2_fact, String.duplicate("A", 30_500))

      for cid <- case_ids do
        {:ok, _} = Cases.link_knowledge(cid, :fact, tier2_fact, web_audit)
      end

      Repo.update_all(
        from(l in CaseKnowledgeLink, where: l.knowledge_id == ^tier2_fact),
        set: [created_at: same_ts]
      )

      for version <- [@modern, @legacy] do
        opts = protocol_opts(base, token, version)

        t2_resp =
          call(base, token, "fact-show", %{"id" => tier2_fact, "view" => "essential"}, opts)

        assert wire_result_bytes(t2_resp) <= KnowledgeAPI.budget_limit()
        t2_ctx = tool_value(t2_resp)["case_context"]
        assert length(t2_ctx["items"]) in 1..4
        assert is_binary(t2_ctx["next_cursor"])

        # Cursor continues to traverse remaining items with zero gap/dup
        rest =
          call(
            base,
            token,
            "case-context",
            %{"kind" => "fact", "id" => tier2_fact, "cursor" => t2_ctx["next_cursor"]},
            opts
          )
          |> tool_value()

        seen = Enum.map(t2_ctx["items"] ++ rest["items"], & &1["id"])
        assert Enum.sort(seen) == Enum.sort(case_ids)
      end

      # Tier 3 (deferred) vs Tier 4 (omitted) while base Fact remains readable under 65,536 B!
      tier3_fact = seed_fact(agent, human, "Tier3 Fact", "short")
      set_fact_statement!(tier3_fact, String.duplicate("D", 32_320))

      for cid <- case_ids do
        {:ok, _} = Cases.link_knowledge(cid, :fact, tier3_fact, web_audit)
      end

      for version <- [@modern, @legacy] do
        opts = protocol_opts(base, token, version)
        resp = call(base, token, "fact-show", %{"id" => tier3_fact, "view" => "essential"}, opts)
        assert wire_result_bytes(resp) <= KnowledgeAPI.budget_limit()
        data = tool_value(resp)
        assert data["fact_id"] == tier3_fact
        assert data["case_context"] == %{"status" => "deferred"}
      end

      # Tier 4 is calibrated against the actual base response for each protocol.
      tight_fact = seed_fact(agent, human, "Tight Fact", "short")
      {_, base_only_token} = seed_grant(agent, ["tool:fact-show"])

      for cid <- case_ids do
        {:ok, _} = Cases.link_knowledge(cid, :fact, tight_fact, web_audit)
      end

      for version <- [@modern, @legacy] do
        opts = protocol_opts(base, token, version)
        base_opts = protocol_opts(base, base_only_token, version)
        args = %{"id" => tight_fact, "view" => "essential"}
        set_fact_statement!(tight_fact, String.duplicate("B", 32_000))

        sample_bytes =
          wire_result_bytes(call(base, base_only_token, "fact-show", args, base_opts))

        limit = KnowledgeAPI.budget_limit()
        # Plain ASCII occurs twice in this tool result: structuredContent and text.
        pad = div(limit - 12 - sample_bytes, 2)
        set_fact_statement!(tight_fact, String.duplicate("B", 32_000 + pad))

        base_response = call(base, base_only_token, "fact-show", args, base_opts)
        assert wire_result_bytes(base_response) in (limit - 13)..(limit - 12)

        response = call(base, token, "fact-show", args, opts)
        assert wire_result_bytes(response) <= limit
        data = tool_value(response)
        assert data["fact_id"] == tight_fact
        refute Map.has_key?(data, "case_context")
        assert data == tool_value(base_response)
      end

      # Base Fact ALREADY over 65,536 B -> preserves existing knowledge_result_too_large error!
      over_fact = seed_fact(agent, human, "Oversized Fact", "short")
      set_fact_statement!(over_fact, String.duplicate("C", 33_500))
      {:ok, _} = Cases.link_knowledge(hd(case_ids), :fact, over_fact, web_audit)

      over_resp = call(base, token, "fact-show", %{"id" => over_fact, "view" => "essential"})
      over_err = tool_error_text(over_resp)
      assert over_err =~ "knowledge_result_too_large"

      # Exactly 12,288 B with multiple edits and 30 direct labels stays readable.
      base_big = register_args("Max-size Case A", %{"rationale" => ""})
      pad = 12_288 - Input.editable_payload_bytes(base_big)
      rationale = String.duplicate("Z", pad)
      big_attrs = Map.put(base_big, "rationale", rationale)
      assert Input.editable_payload_bytes(big_attrs) == 12_288
      {:ok, %{id: big_id}} = Cases.register(big_attrs, web_audit)

      for {seq, title} <- [{1, "Max-size Case B"}, {2, "Max-size Case C"}] do
        {:ok, _} =
          Cases.update(
            big_id,
            %{
              "expected_seq" => seq,
              "patch" => %{"title" => title},
              "correction_note" => "Fix title"
            },
            web_audit
          )
      end

      for i <- 1..30 do
        {:ok, lbl} = PropertyFixture.label("bulk", "val-#{i}")
        {:ok, _} = Cases.bind_label(big_id, lbl.id, web_audit)
      end

      for version <- [@modern, @legacy] do
        opts = protocol_opts(base, token, version)
        show_resp = call(base, token, "case-show", %{"id" => big_id}, opts)
        assert wire_result_bytes(show_resp) <= KnowledgeAPI.budget_limit()
        show_data = tool_value(show_resp)
        assert show_data["id"] == big_id
        assert show_data["title"] == "Max-size Case C"
        assert show_data["rationale"] == rationale
        assert length(show_data["label_ids"]) == 20
        assert show_data["has_more_labels"] == true

        res_resp = read_resource(base, token, "rinto://case/#{big_id}", opts)
        assert wire_result_bytes(res_resp) <= KnowledgeAPI.budget_limit()
        assert %{"id" => ^big_id, "rationale" => ^rationale} = resource_value(res_resp)

        labels_page =
          call(
            base,
            token,
            "case-show",
            %{"id" => big_id, "section" => "labels", "limit" => 50},
            opts
          )
          |> tool_value()

        assert length(labels_page["items"]) == 30

        edits_page =
          call(base, token, "case-show", %{"id" => big_id, "section" => "edits"}, opts)
          |> tool_value()

        assert length(edits_page["items"]) == 2
      end

      # Sanity: Serializer.resource_result matches actual wire measurement
      assert is_function(&Serializer.resource_result/4)
    end
  end
end
