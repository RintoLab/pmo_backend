defmodule RintoPMOWeb.MCP.CredentialHTTPTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias FastestMCP.Registry, as: MCPRegistry
  alias FastestMCP.ServerRuntime
  alias FastestMCP.Transport.Serializer

  alias RintoPMO.{
    Actors,
    Annotations,
    Attachments,
    Calendar,
    DirectUploadFixture,
    Documents,
    ImageFixtures,
    MCPCredentials,
    Repo,
    Requirements,
    Reviews,
    WorksetPrototypes
  }

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Annotations.{Annotation, AnnotationReply}
  alias RintoPMO.Attachments.{Attachment, Key, Storage, Upload}
  alias RintoPMO.Cases.Case

  alias RintoPMO.Documents.{
    Categories,
    ChangeCache,
    ChangeSnapshot,
    Document,
    DocumentBlock,
    DocumentRevision,
    NativeDocuments,
    RevisionEvent,
    WorkingCopy
  }

  alias RintoPMO.EventBus.{KnowledgeCard, Receipt}

  alias RintoPMO.Knowledge.{
    Facts,
    Habits,
    Labels,
    Skill,
    SkillLabel,
    SkillRevision,
    SkillRevisionFile,
    SkillRevisionSource,
    Skills
  }

  alias RintoPMO.LegacyKnowledgeFixture

  alias RintoPMO.MCPCredentials.{Credential, Grants}
  alias RintoPMO.References.{Resolver, Web}
  alias RintoPMO.Requirements.{Requirement, StatusEntry, Tracking}
  alias RintoPMO.Reviews.Review
  alias RintoPMO.Tasks.Task, as: PMOTask

  alias RintoPMOWeb.MCP.{
    Capabilities,
    FixtureEndpoint,
    PaginationFixtureServer,
    ResourceDetails,
    ResourceReleaseFixtureServer,
    Server
  }

  alias RintoPMOWeb.MCP.Servers.All
  alias RintoPMOWeb.V1.AnnotationJSON

  @management "/api/v1/mcp-tokens"
  @resource_types ~w(annotation block case document draft_book fact habit proposal requirement skill)
  @release_origin "https://pmo.example.test:8443"
  @knowledge_show_grants ~w(tool:fact-show tool:habit-show tool:skill-show)
  @modern "2026-07-28"
  @legacy "2025-11-25"
  @image_limit 20_000_000
  @prepare "attachment-prepare_upload"
  @download "attachment-get_download_url"
  @prepare_grant "tool:attachment-prepare_upload"
  @download_grant "tool:attachment_download_url"
  @convert "link-convert"
  @convert_grant "tool:link-convert"
  @retired_resolve_grant "tool:reference-resolve"
  @estimate_prompt "requirement-estimate"
  @calibration "planning-calibration"
  @prompt_grant "prompt:planning-estimate_requirement"
  @calibration_grant "tool:#{@calibration}"
  @s3_endpoint System.get_env("ATTACHMENT_TEST_S3_ENDPOINT")
  @document_label_tools ~w(document-bind_label document-unbind_label)
  @published_names Enum.sort([
                     @download,
                     @prepare
                     | @document_label_tools ++
                         ~w(fact-list fact-show fact-list_annotations fact-create_annotation fact-reply_annotation fact-register
                           fact-propose_correction fact-confirm fact-reject fact-bind_label
                           fact-unbind_label
                           habit-list habit-show habit-list_annotations habit-create_annotation habit-reply_annotation habit-register
                           habit-propose_correction habit-confirm habit-reject habit-bind_label
                           habit-unbind_label label-list property-list property-write
                           document-list document-show document-create document-classify
                           document-get_content document-update_content document-list_proposals
                           document-list_categories document-set_category document-list_revisions document-search
                           document-get_proposal document-pin_proposal document-list_backlinks
                           document-list_annotations document-get_annotation document-create_annotation
                           document-reply_annotation link-convert skill-create skill-list
                           skill-show skill-export skill-bind_label skill-unbind_label planning-calibration business-search)
                   ])
  @draft_book_show "draft_book-show_document"
  @draft_book_show_grant "tool:#{@draft_book_show}"
  @draft_book_grants Enum.map(
                       ~w(list create update archive restore document_create document_update),
                       &{"draft_book-" <> &1, "tool:workset_" <> &1}
                     ) ++
                       Enum.map(
                         ~w(draft_book-prototype_create draft_book-prototype_append_files),
                         &{&1, "tool:" <> &1}
                       ) ++ [{@draft_book_show, @draft_book_show_grant}]
  @draft_book_names Enum.map(@draft_book_grants, &elem(&1, 0))
  @draft_book_version_names ~w(draft_book-list_revisions draft_book-get_revision draft_book-list_annotations draft_book-create_annotation draft_book-reply_annotation)
  @requirement_grants Enum.map(
                        ~w(list create update transition set_estimate),
                        &{"requirement-" <> &1, "tool:requirement_" <> &1}
                      ) ++
                        [
                          {"requirement-schedule", "tool:requirement-schedule"},
                          {"requirement-bind_multica_issue", "tool:bind_requirement_issue"}
                        ]
  @requirement_names Enum.map(@requirement_grants, &elem(&1, 0))
  @case_names ~w(case-list case-search case-show case-list_revisions case-get_revision
                 case-register case-update case-link_fact case-unlink_fact case-link_habit case-unlink_habit
                 case-bind_label case-unbind_label case-void case-unvoid)
  @requirement_body_names ~w(requirement-list_revisions requirement-get_revision requirement-list_annotations requirement-create_annotation requirement-reply_annotation)
  @all_published_names Enum.sort(
                         @published_names ++
                           @draft_book_names ++
                           @draft_book_version_names ++
                           @requirement_names ++ @requirement_body_names ++ @case_names
                       )
  @legacy_fact_names ~w(fact_archive fact_confirm fact_label_bind fact_label_list
                        fact_label_unbind fact_list fact_propose_correction fact_register
                        fact_retry_embedding fact_search fact_show fact_skill_read)

  setup :set_mox_global

  setup tags do
    plug = if tags[:fixture], do: FixtureEndpoint, else: @endpoint
    {:ok, base: listen(plug)}
  end

  defp listen(plug) do
    listener =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: plug
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
    "http://localhost:#{port}"
  end

  defp release_fixture(unpublished) do
    start_supervised!({ResourceReleaseFixtureServer, unpublished: unpublished})
    listen({FixtureEndpoint, server: ResourceReleaseFixtureServer})
  end

  # Fixed v1 audit inventory, split by which change retired each definition.
  @removed_names ~w(
    actor_list calibration fact_archive fact_confirm fact_label_bind fact_label_list
    fact_label_unbind fact_list fact_propose_correction fact_register fact_retry_embedding
    fact_search fact_show fact_skill_read guide habit_archive habit_confirm habit_label_bind
    habit_label_list habit_label_unbind habit_list habit_register habit_search habit_show
    habit_skill_read habit_update history job_show label_cleanup label_create label_list
    reference_read requirement_show requirement_status_log
    requirement_tracking review_archive review_create review_document_create review_document_list
    review_document_revision review_document_revisions review_document_show review_document_update
    review_list review_restore review_show review_update schedule search skill_confirm
    skill_label_bind skill_label_list skill_label_unbind skill_list skill_review_source skill_show
    skill_submit skill_update task_assign task_cancel task_claim task_complete task_create
    task_delete task_list task_release task_reopen task_show task_start task_stats task_sync
    task_update workset_archive workset_create workset_document_create workset_document_list
    workset_document_revision workset_document_revisions workset_document_show
    workset_document_update workset_list workset_restore workset_show workset_update
  )
  @removed_by_project_retirement ~w(project_list project_show)
  @previously_absent_names ~w(
    attachment_download_url attachment_upload doc_annotate doc_annotation doc_annotation_reply
    doc_annotations doc_backlinks doc_classify doc_contentions doc_create doc_list
    doc_pin_proposal doc_proposal doc_proposals doc_propose doc_publish_draft doc_revision
    doc_revisions doc_save_working_copy doc_show doc_working_changes doc_working_copy
    reference_resolve requirement_create requirement_estimate_history requirement_estimate_request
    requirement_estimate_request_show requirement_estimate_resolve requirement_estimate_retry
    requirement_list requirement_set_estimate requirement_transition requirement_update
  )

  test "native own conflict save returns one receipt under the existing grant", %{
    base: base,
    current_actor: owner
  } do
    stub_with(RintoPMO.DocumentsMock, Documents)
    author = insert(:multica_agent)
    fixture = RintoPMO.PendingResolutionFixture.seed(owner, author)
    {credential_id, token} = seed_grant(author, ["tool:document-update_content"])

    args =
      RintoPMO.PendingResolutionFixture.scope(fixture.doc)
      |> Map.merge(%{
        "document_id" => fixture.doc.id,
        "intent" => "proposal_only",
        "expected_mode" => "manual",
        "working_copy_id" => fixture.blocker.working_copy_id,
        "working_copy_version" => fixture.blocker.working_copy_version,
        "resolve_pending_ids" => [fixture.p]
      })

    assert names(mcp(base, token, "tools/list")) == ["document-update_content"]
    pending_id = fixture.p
    author_id = author.id

    assert %{
             "outcome" => "working_copy_saved",
             "pending_resolutions" => [
               %{
                 "outcome" => "saved_by_author",
                 "pending_id" => ^pending_id,
                 "resolved_by_actor_id" => ^author_id
               }
             ]
           } = value(call(base, token, "document-update_content", args))

    assert :ok = MCPCredentials.revoke(owner, credential_id)
    assert %{status: 401} = call(base, token, "document-update_content", args)
  end

  test "tools/list paginates the credential's exact authorized tool set" do
    allowed = for n <- 1..101, do: "pagination-fixture-#{1000 + 2 * n}"
    ungranted = ~w(pagination-fixture-1051 pagination-fixture-1199)
    start_supervised!({PaginationFixtureServer, fixture_tool_names: allowed ++ ungranted})
    base = listen({FixtureEndpoint, server: PaginationFixtureServer})

    grants = ["tool:workset_list", "tool:requirement_list" | Enum.map(allowed, &"tool:#{&1}")]
    {_id, token} = seed_grant(insert(:multica_agent), grants)

    first = mcp(base, token, "tools/list")
    assert %{status: 200, body: %{"result" => %{"nextCursor" => cursor}}} = first
    assert is_binary(cursor) and cursor != ""

    last = mcp(base, token, "tools/list", %{"cursor" => cursor})
    assert %{status: 200, body: %{"result" => last_page}} = last
    refute Map.has_key?(last_page, "nextCursor")

    listed = names(first) ++ names(last)
    assert names(first) != [] and names(last) != []
    assert Enum.uniq(listed) == listed
    assert Enum.sort(listed) == Enum.sort(~w(draft_book-list requirement-list) ++ allowed)
  end

  test "retired names are absent from definition, discovery, dispatch and issuance", %{base: base} do
    retired = @removed_names ++ @removed_by_project_retirement ++ @previously_absent_names
    assert length(@removed_names) == 84
    assert length(Enum.uniq(retired)) == 119
    assert length(retired) == 119

    internal = Server.definition(All, []).tools

    assert Enum.sort(Enum.map(internal, & &1.name)) == @all_published_names
    assert :ok = Capabilities.validate(["tool:business-search"])

    assert %{status: 200, body: %{"tools" => tools}} = web(base, :get, @management <> "/catalog")
    assert Enum.sort(Enum.map(tools, & &1["name"])) == @all_published_names
    assert Enum.all?(tools, &(&1["aliases"] == []))

    legacy_keys = Enum.map(retired, &"tool:#{&1}")
    current_keys = Enum.map(tools, & &1["key"])
    {_id, token} = seed_grant(insert(:multica_agent), legacy_keys)

    # Stored keys for renamed tools are still usable, but not as protocol names.
    expected =
      for %{"name" => name, "key" => key} <- tools,
          key in legacy_keys or Capabilities.legacy_of(key) in legacy_keys,
          do: name

    assert names(mcp(base, token, "tools/list")) == Enum.sort(expected)

    unavailable = rejection(call(base, token, "unregistered_tool"))

    for name <- retired do
      assert rejection(call(base, token, name)) == unavailable, name
    end

    for key <- legacy_keys -- current_keys do
      assert {:error, :invalid_capability_keys} = Capabilities.validate([key])
    end
  end

  test "business-search is issued explicitly and independently gates every source over MCP HTTP",
       %{base: base} do
    key = "tool:business-search"
    tool = "business-search"
    fact_keys = ~w(tool:fact-list resource_template:rinto://fact/{id})
    agent = insert(:multica_agent)
    audit = %{actor_id: agent.id, channel: "mcp"}
    {old_id, old_token} = seed_grant(agent, fact_keys)
    args = %{q: "R35-HTTP", sources: ~w(draft_book_item requirement_body fact habit), limit: 1}

    assert %{status: 200, body: catalog} = web(base, :get, @management <> "/catalog")
    assert catalog["mapping_version"] == "r8.7"

    assert %{"resource" => "business_search", "operation" => "read", "capability_keys" => [key]} in catalog[
             "cells"
           ]

    assert names(mcp(base, old_token, "tools/list")) == ["fact-list"]

    assert rejection(call(base, old_token, tool, args)) ==
             rejection(call(base, old_token, "unregistered_tool"))

    {_, search_only} = issue_search(base, catalog, agent, [key])
    assert names(mcp(base, search_only, "tools/list")) == [tool]
    withdrawn = release_fixture([key])
    assert names(mcp(withdrawn, search_only, "tools/list")) == []

    assert rejection(call(withdrawn, search_only, tool, args)) ==
             rejection(call(withdrawn, search_only, "unregistered_tool"))

    error = call(base, search_only, tool, args)
    assert tool_error(error) =~ "403 (forbidden)"
    assert %{"result" => result} = rpc_body(error.body)
    refute Map.has_key?(result, "structuredContent")

    for title <- ["R35-HTTP first", "R35-HTTP second"] do
      assert {:ok, %{"fact_id" => id, "pending_revision_id" => revision}} =
               LegacyKnowledgeFixture.register(
                 Facts,
                 %{subject: title, statement: "A match", request_id: title},
                 audit
               )

      assert {:ok, _} =
               Facts.confirm(
                 %{id: id, revision_id: revision, expected_current_revision_id: nil},
                 audit
               )
    end

    {granted_id, token} = issue_search(base, catalog, agent, [key | fact_keys])
    assert names(mcp(base, token, "tools/list")) == [tool, "fact-list"]

    assert %{
             "applied_sources" => ["fact"],
             "source_counts" => %{"fact" => 2},
             "total" => 2,
             "items" => [%{"id" => first}],
             "next_cursor" => cursor
           } = value(call(base, token, tool, args))

    next = Map.put(args, :cursor, cursor)

    assert %{"total" => 2, "items" => [%{"id" => second}], "next_cursor" => nil} =
             value(call(base, token, tool, next))

    refute first == second

    assert %{"total" => 0, "source_counts" => %{"fact" => 0}, "items" => [], "next_cursor" => nil} =
             value(call(base, token, tool, %{args | q: "not-a-match"}))

    assert tool_error(call(base, token, tool, %{args | sources: ["habit"]})) =~ "403 (forbidden)"

    assert tool_error(call(base, token, tool, %{args | q: String.duplicate("甲", 1364) <> "💡a"})) =~
             "422 (validation_error)"

    assert rejection(call(base, token, tool, %{args | sources: ["fact", "fact"]})) ==
             rejection(call(base, token, "unregistered_tool"))

    assert Repo.get!(Credential, old_id).capability_keys == Enum.sort(fact_keys)

    assert %{status: 200} = replace_grants(base, granted_id, [key, "tool:fact-list"])
    denied = call(base, token, tool, next)
    assert tool_error(denied) =~ "403 (forbidden)"
    assert %{"result" => result} = rpc_body(denied.body)
    refute Map.has_key?(result, "structuredContent")
  end

  defp issue_search(base, catalog, agent, keys) do
    assert %{status: 201, body: %{"credential" => credential, "token" => token}} =
             web(base, :post, @management, %{
               actor_id: agent.id,
               catalog_version: catalog["catalog_version"],
               capability_keys: keys
             })

    assert credential["capability_keys"] == Enum.sort(keys)
    {credential["id"], token}
  end

  @tag :tmp_dir
  test "skill-export reads the current revision without modifying knowledge or receipts", %{
    base: base,
    tmp_dir: tmp_dir
  } do
    agent = insert(:multica_agent)
    {_, token} = seed_grant(agent, ~w(tool:skill-create tool:skill-export tool:skill-bind_label))

    {source_id, source_revision_id} =
      skill_source(Facts, %{actor_id: agent.id, channel: "mcp"}, "Fact")

    sources = [%{source_id: source_id, source_revision_id: source_revision_id}]

    %{"id" => id, "revision_id" => r1} =
      value(call(base, token, "skill-create", %{name: "old", summary: "old", body: "old"}))

    skill = %{
      skill_id: id,
      base_revision_id: r1,
      name: "current-skill",
      summary: "当前版本",
      body: "---\r\nOriginal header\r\n---\r\n正文  ",
      sources: sources
    }

    assert %{"id" => ^id, "revision_id" => r2} =
             value(call(base, token, "skill-create", skill))

    {:ok, label} = RintoPMO.PropertyFixture.label("scope", "A")
    value(call(base, token, "skill-bind_label", %{id: id, label_id: label.id}))

    tables = [Skill, SkillRevision, SkillRevisionSource, SkillRevisionFile, SkillLabel, Receipt]
    snapshot = fn -> Enum.map(tables, &MapSet.new(Repo.all(&1))) end
    before = snapshot.()
    expected_content = "---\nname: current-skill\ndescription: 当前版本\n---\n" <> skill.body

    for format <- [%{}, %{format: "markdown"}] do
      assert value(call(base, token, "skill-export", Map.put(format, :id, id))) == %{
               "id" => id,
               "revision_id" => r2,
               "format" => "markdown",
               "filename" => "SKILL.md",
               "content" => expected_content
             }
    end

    archive = value(call(base, token, "skill-export", %{id: id, format: "archive"}))
    assert %{"content_base64" => base64} = archive

    assert archive == %{
             "id" => id,
             "revision_id" => r2,
             "format" => "archive",
             "filename" => "skill.zip",
             "content_base64" => base64
           }

    path = Path.join(tmp_dir, "skill.zip")
    File.write!(path, Base.decode64!(base64))

    assert {:ok, [{~c"SKILL.md", ^expected_content}]} =
             :zip.extract(String.to_charlist(path), [:memory])

    assert tool_error(call(base, token, "skill-export", %{id: r2})) =~ "(not_found)"
    assert snapshot.() == before
  end

  test "skill-export requires its own grant and advertises a read-only schema", %{base: base} do
    agent = insert(:multica_agent)
    {_, export} = seed_grant(agent, ["tool:skill-export"])
    {_, show} = seed_grant(agent, ["tool:skill-show"])
    id = UUIDv7.generate()

    assert names(mcp(base, show, "tools/list")) == ["skill-show"]

    assert %{body: %{"result" => %{"tools" => [tool]}}} =
             mcp(base, export, "tools/list")

    assert %{
             "name" => "skill-export",
             "annotations" => %{"readOnlyHint" => true},
             "inputSchema" => %{
               "required" => ["id"],
               "additionalProperties" => false,
               "properties" => %{
                 "id" => %{"type" => "string"},
                 "format" => %{"enum" => ["archive", "markdown"], "default" => "markdown"}
               }
             }
           } = tool

    assert rejection(call(base, show, "skill-export", %{id: id})) ==
             rejection(call(base, show, "unregistered_tool"))

    assert rejection(call(base, export, "skill-show", %{id: id})) ==
             rejection(call(base, export, "unregistered_tool"))

    assert tool_error(call(base, export, "skill-export", %{id: id})) =~ "(not_found)"

    {_, resource} = seed_grant(agent, [resource_grant("skill")])
    assert discovered_templates(base, resource) == [resource_template("skill")]
    assert names(mcp(base, resource, "tools/list")) == []

    assert rejection(call(base, resource, "skill-export", %{id: id})) ==
             rejection(call(base, resource, "unregistered_tool"))
  end

  test "withdrawing skill-export disables discovery and dispatch with a stored grant", %{
    base: base
  } do
    {_, token} = seed_grant(insert(:multica_agent), ["tool:skill-export"])
    id = UUIDv7.generate()
    assert names(mcp(base, token, "tools/list")) == ["skill-export"]

    hidden = release_fixture(["tool:skill-export"])
    assert names(mcp(hidden, token, "tools/list")) == []

    assert rejection(call(hidden, token, "skill-export", %{id: id})) ==
             rejection(call(hidden, token, "unregistered_tool"))
  end

  test "skill-export preserves tool errors for invalid arguments", %{base: base} do
    agent = insert(:multica_agent)
    {_, token} = seed_grant(agent, ~w(tool:skill-create tool:skill-export))

    %{"id" => id} =
      value(call(base, token, "skill-create", %{name: "N", summary: "S", body: "正文\n\""}))

    for args <- [
          %{},
          %{id: 1},
          %{id: "invalid"},
          %{id: id, format: nil},
          %{id: id, format: "zip"}
        ] do
      assert tool_error(call(base, token, "skill-export", args)) =~ "(validation_error)"
    end
  end

  test "Skill file snapshots survive old clients, replacement and clearing", %{base: base} do
    grants = [
      resource_grant("skill")
      | ~w(tool:skill-create tool:skill-show tool:skill-list tool:skill-export)
    ]

    {_, token} = seed_grant(insert(:multica_agent), grants)

    file = %{
      "path" => "SKILL.md.bak/a",
      "content" => "---\r\n[missing](rinto://attachment/#{UUIDv7.generate()})\r\n"
    }

    doc = %{"path" => "references/配置.md", "content" => "old"}
    script = %{"path" => "scripts/cleanup.sh", "content" => "echo never-run\n"}
    input = %{name: "Sample", summary: "Files", body: "Body"}
    create = fn attrs -> value(call(base, token, "skill-create", Map.merge(input, attrs))) end

    assert %{"id" => id, "revision_id" => r1} = create.(%{files: [doc, file]})

    assert %{"revision_id" => r2} =
             create.(%{skill_id: id, base_revision_id: r1, body: "updated"})

    new = [Map.put(file, "content", ""), script]
    assert %{"revision_id" => r3} = create.(%{skill_id: id, base_revision_id: r2, files: new})
    assert [row] = value(call(base, token, "skill-list"))
    assert Enum.sort(Map.keys(row)) == ~w(content_seq id name revision_id summary)

    assert %{"revision_id" => ^r3, "content_base64" => zip} =
             value(call(base, token, "skill-export", %{id: id, format: "archive"}))

    assert {:ok,
            [
              {~c"SKILL.md", _},
              {~c"SKILL.md.bak/a", ""},
              {~c"scripts/cleanup.sh", "echo never-run\n"}
            ]} =
             :zip.extract(Base.decode64!(zip), [:memory])

    assert %{"revision_id" => r4} = create.(%{skill_id: id, base_revision_id: r3, files: []})
    detail = value(call(base, token, "skill-show", %{id: id, include_revisions: true}))
    uri = "rinto://skill/#{id}?include_revisions=true"
    assert resource_value(base, token, uri, uri) == detail
    assert %{"revision_id" => ^r4, "files" => [], "revisions" => history} = detail

    assert Enum.map(history, &{&1["revision_id"], &1["files"]}) ==
             [{r4, []}, {r3, new}, {r2, [file, doc]}, {r1, [file, doc]}]
  end

  test "skill-create rejects malformed snapshots before committing any change", %{base: base} do
    token = issue_tool(base, insert(:multica_agent), "skill-create")
    file = %{path: "keep", content: "old"}
    input = %{name: "Name", summary: "Summary", body: "OK", files: [file]}
    %{"id" => id, "revision_id" => revision} = value(call(base, token, "skill-create", input))
    snapshot = skill_snapshot()

    for attrs <- [input, Map.merge(input, %{skill_id: id, base_revision_id: revision})] do
      submit = fn changes -> call(base, token, "skill-create", Map.merge(attrs, changes)) end

      for invalid <- [
            nil,
            "x",
            [%{}],
            [%{path: "a"}],
            [%{content: ""}],
            [Map.put(file, :mode, 1)]
          ] do
        assert {_, -32_602} = rejection(submit.(%{files: invalid}))
      end

      for path <- ["SKILL.md/a.txt", "Skill.Md/sub/a", "keep/a", "KEEP", "../a"] do
        error = tool_error(submit.(%{files: [file, %{file | path: path}]}))
        assert error =~ "422 (validation_error)"
        assert error =~ "files"
      end

      for invalid <- [
            %{files: [%{file | content: "a\0"}]},
            %{body: " "},
            %{body: "x\0"},
            %{name: String.duplicate("n", 513)},
            %{summary: String.duplicate("s", 2049)}
          ] do
        assert tool_error(submit.(invalid)) =~ "422 (validation_error)"
      end

      assert tool_error(submit.(%{body: "[missing](rinto://attachment/#{UUIDv7.generate()})"})) =~
               "unresolvable_references"

      bad = %{source_id: UUIDv7.generate(), source_revision_id: UUIDv7.generate()}
      assert tool_error(submit.(%{sources: [bad]})) =~ "skill_source_conflict"
      assert skill_snapshot() == snapshot
    end
  end

  defp skill_snapshot do
    import Ecto.Query, only: [from: 2]
    tables = [Skill, SkillRevision, SkillRevisionSource, SkillRevisionFile, Receipt, Oban.Job]
    changes = Repo.all(from(c in "knowledge_changes", select: c.id))
    {Enum.map(tables, &MapSet.new(Repo.all(&1))), MapSet.new(changes)}
  end

  test "MCP entry limit rejects oversized JSON before skill-create", %{} do
    base = listen({FixtureEndpoint, server: All, max_body_bytes: 1024})
    token = issue_tool(base, insert(:multica_agent), "skill-create")
    attrs = %{name: "Name", summary: "Summary", body: String.duplicate("x", 1025)}
    before = skill_snapshot()
    assert %{status: 413} = call(base, token, "skill-create", attrs)
    assert skill_snapshot() == before
  end

  test "large knowledge detail labels stay complete across both protocols", %{base: base} do
    actor = insert(:multica_agent)
    audit = %{actor_id: actor.id, channel: "mcp"}
    {id, revision} = skill_source(Facts, audit, "unchanged")
    {_, token} = seed_grant(actor, ["tool:fact-show", resource_grant("fact")])
    uri = "rinto://fact/#{id}"
    sessions = [[version: @modern], resource_session(base, token)]

    ids = for n <- 1..90, do: bind_long_label(id, n)
    {:ok, partial} = Facts.mcp_show(%{id: id})
    encoded = Serializer.tool_result(partial, nil, protocol_version: @modern)
    # Each ASCII byte appears in both structuredContent and the text fallback.
    padding = div(65_536 - byte_size(JSON.encode!(encoded)), 2)
    count = 128 + div(padding, length(ids))
    assert count in 129..254
    {long, [one | rest]} = Enum.split(ids, rem(padding, length(ids)))
    pad_labels(long, count + 1)
    pad_labels([one | rest], count)

    for opts <- sessions do
      assert %{"revision_id" => ^revision, "labels" => labels} =
               resource_value(base, token, uri, uri, opts)

      assert length(labels) == length(ids)

      full_uri = uri <> "?view=full"

      assert %{"revision_id" => ^revision, "labels" => full_labels} =
               resource_value(base, token, full_uri, full_uri, opts)

      assert length(full_labels) == length(ids)
    end

    pad_labels([one], count + 1)
    assert {:ok, _} = Facts.mcp_show(%{id: id})

    for opts <- sessions do
      assert %{"revision_id" => ^revision, "labels" => labels} =
               resource_value(base, token, uri, uri, opts)

      response =
        mcp(base, token, "tools/call", %{"name" => "fact-show", "arguments" => %{id: id}}, opts)

      assert %{"revision_id" => ^revision, "labels" => ^labels} = value(response)
    end

    for n <- 91..231, do: bind_long_label(id, n)

    assert {:ok, expanded} = Facts.mcp_show(%{id: id})
    assert length(expanded.labels) == 231
    assert byte_size(JSON.encode!(expanded)) > 65_536
    assert {:ok, %{revision_id: ^revision}} = Facts.show(%{id: id})
  end

  test "document-backed Case editing and full one-layer reads use exact grants", %{base: base} do
    actor = insert(:multica_agent)
    audit = %{actor_id: actor.id, channel: "mcp"}
    {fact_id, fact_revision} = skill_source(Facts, audit, "Case evidence target")
    markdown = String.duplicate("判🙂\"\n", 9000) <> "末尾"

    assert %{status: 201, body: %{"id" => id, "revision_id" => revision}} =
             web(base, :post, "/api/v1/cases", %{
               request_id: UUIDv7.generate(),
               title: "Judgment",
               markdown: markdown
             })

    assert %{status: 200} = web(base, :put, "/api/v1/cases/#{id}/facts/#{fact_id}")

    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "revision_id" => ^fact_revision,
                 "current_revision_id" => ^fact_revision,
                 "cases" => [%{"id" => ^id, "markdown" => ^markdown}]
               }
             }
           } =
             web(
               base,
               :get,
               "/api/v1/facts/#{fact_id}/revisions/#{fact_revision}?include_cases=true"
             )

    assert %{status: 404} =
             web(
               base,
               :get,
               "/api/v1/facts/#{fact_id}/revisions/#{revision}?include_cases=true"
             )

    assert %{status: 400} =
             web(
               base,
               :get,
               "/api/v1/facts/#{fact_id}/revisions/#{fact_revision}?include_cases=true&include_cases=true"
             )

    assert %{status: 200, body: %{"items" => [%{"id" => ^id}]}} =
             web(base, :get, "/api/v1/cases/search?q=" <> URI.encode_www_form("末尾"))

    {_, narrow} = seed_grant(actor, ["tool:fact-show"])
    refute Map.has_key?(value(call(base, narrow, "fact-show", %{id: fact_id})), "cases")

    {_, token} =
      seed_grant(actor, [
        "tool:fact-show",
        "tool:case-update",
        "resource_template:rinto://case/{id}"
      ])

    uri = "rinto://case/#{id}"

    for opts <- [[version: @modern], resource_session(base, token)] do
      edited_uri = uri <> "?scope=content"

      assert %{"revision_id" => ^revision, "blocks" => blocks} =
               resource_value(base, token, edited_uri, edited_uri, opts)

      assert Enum.map_join(blocks, & &1["content"]) == markdown

      data = resource_value(base, token, uri, uri, opts)
      assert data["markdown"] == markdown

      assert [
               %{
                 "id" => ^fact_id,
                 "revision_id" => ^fact_revision,
                 "content_source" => "dedicated"
               } = fact
             ] = data["facts"]

      refute Map.has_key?(fact, "cases")
      refute Map.has_key?(fact, "document_id")

      result =
        mcp(
          base,
          token,
          "tools/call",
          %{"name" => "fact-show", "arguments" => %{id: fact_id}},
          opts
        )

      assert %{"cases" => [%{"id" => ^id, "markdown" => ^markdown}]} = value(result)
    end

    for name <- ["case-show", "case-get_revision", "case-delete"] do
      assert %{"error" => _} =
               rpc_body(call(base, token, name, %{id: id, revision_id: revision}).body)
    end

    assert %{status: 401} = web(base, :get, "/api/v1/cases/#{id}/deletion-impact", nil, token)
  end

  test "option A candidate access via D, dedicated/legacy mixed peers, and immediate C/D revocation over MCP",
       %{base: base} do
    agent = insert(:multica_agent)
    audit = %{actor_id: agent.id, channel: "mcp"}

    {_, writer} =
      seed_grant(agent, ~w(
        tool:fact-register tool:fact-propose_correction tool:fact-show
        tool:habit-register tool:habit-show
      ))

    # Pending-only dedicated Fact & Habit
    assert %{"id" => pending_fact, "revision_id" => pending_fact_rev} =
             value(
               call(base, writer, "fact-register", %{
                 "title" => "Pending Dedicated Fact",
                 "markdown" => "Pending fact body",
                 "request_id" => UUIDv7.generate()
               })
             )

    assert %{"id" => pending_habit, "revision_id" => pending_habit_rev} =
             value(
               call(base, writer, "habit-register", %{
                 "title" => "Pending Dedicated Habit",
                 "markdown" => "Pending habit body",
                 "request_id" => UUIDv7.generate()
               })
             )

    # Confirmed dedicated Fact A with a newer pending revision B (physical is_latest == B)
    assert %{"id" => dual_fact, "revision_id" => dual_rev_a} =
             value(
               call(base, writer, "fact-register", %{
                 "title" => "Confirmed Fact A",
                 "markdown" => "Confirmed body A",
                 "request_id" => UUIDv7.generate()
               })
             )

    assert {:ok, _} =
             Facts.confirm(
               %{id: dual_fact, revision_id: dual_rev_a, expected_current_revision_id: nil},
               audit
             )

    assert %{"revision_id" => dual_rev_b} =
             value(
               call(base, writer, "fact-propose_correction", %{
                 "id" => dual_fact,
                 "base_revision_id" => dual_rev_a,
                 "expected_pending_revision_id" => nil,
                 "title" => "Pending Fact B",
                 "markdown" => "Pending body B",
                 "request_id" => UUIDv7.generate()
               })
             )

    refute dual_rev_a == dual_rev_b

    # Confirmed legacy Fact for mixed dedicated + legacy peer check
    {legacy_fact, legacy_rev} = skill_source(Facts, audit, "Mixed legacy statement")

    assert %{status: 201, body: %{"id" => case_id}} =
             web(base, :post, "/api/v1/cases", %{
               request_id: UUIDv7.generate(),
               title: "Option A Case",
               markdown: "Case body"
             })

    assert %{status: 200} = web(base, :put, "/api/v1/cases/#{case_id}/facts/#{dual_fact}")
    assert %{status: 200} = web(base, :put, "/api/v1/cases/#{case_id}/facts/#{legacy_fact}")

    # Without D (only list/confirm/case-show/link), pending-only link is rejected and hidden
    {_, no_d_token} =
      seed_grant(agent, ~w(
        tool:case-show tool:case-link_fact tool:case-unlink_fact
        tool:case-link_habit tool:case-unlink_habit
        tool:fact-list tool:habit-list tool:fact-confirm tool:habit-confirm
      ))

    assert tool_error(
             call(base, no_d_token, "case-link_fact", %{id: case_id, target_id: pending_fact})
           ) =~ "forbidden"

    assert tool_error(
             call(base, no_d_token, "case-link_habit", %{
               id: case_id,
               target_id: pending_habit
             })
           ) =~ "forbidden"

    # Link via D = tool:<type>-show and via D = resource_template:rinto://<type>/{id}
    {_, show_d_token} =
      seed_grant(agent, ~w(
        tool:case-show tool:case-link_fact tool:case-unlink_fact tool:fact-show
      ))

    {_, tmpl_d_token} =
      seed_grant(agent, ~w(
        resource_template:rinto://case/{id}
        tool:case-link_fact tool:case-unlink_fact
        tool:case-link_habit tool:case-unlink_habit
        resource_template:rinto://fact/{id}
        resource_template:rinto://habit/{id}
      ))

    assert %{"changed" => true} =
             value(
               call(base, show_d_token, "case-link_fact", %{
                 id: case_id,
                 target_id: pending_fact
               })
             )

    assert %{"changed" => true} =
             value(
               call(base, tmpl_d_token, "case-link_habit", %{
                 id: case_id,
                 target_id: pending_habit
               })
             )

    # Without D, case-show omits both facts and habits completely (no candidate or detail leak)
    no_d_view = value(call(base, no_d_token, "case-show", %{id: case_id}))
    refute Map.has_key?(no_d_view, "facts")
    refute Map.has_key?(no_d_view, "habits")

    # With D (tool:fact-show only), case-show exposes mixed dedicated+legacy confirmed peers
    # (exact rev A, never physical latest B) AND pending-only Fact, while omitting habits.
    show_d_view = value(call(base, show_d_token, "case-show", %{id: case_id}))
    refute Map.has_key?(show_d_view, "habits")
    by_id = Map.new(show_d_view["facts"], &{&1["id"], &1})
    assert Map.keys(by_id) |> Enum.sort() == Enum.sort([dual_fact, legacy_fact, pending_fact])

    assert %{
             "revision_id" => ^dual_rev_a,
             "status" => "confirmed",
             "content_source" => "dedicated",
             "title" => "Confirmed Fact A",
             "markdown" => "Confirmed body A"
           } = by_id[dual_fact]

    refute Map.has_key?(by_id[dual_fact], "document_id")

    assert %{
             "revision_id" => ^legacy_rev,
             "status" => "confirmed",
             "content_source" => "dedicated",
             "markdown" => "Mixed legacy statement"
           } = by_id[legacy_fact]

    refute Map.has_key?(by_id[legacy_fact], "document_id")

    # With D (both tool and resource template), case-show / rinto://case/{id} exposes pending-only peers
    for {token, reader} <- [
          {show_d_token, fn t -> value(call(base, t, "case-show", %{id: case_id})) end},
          {tmpl_d_token,
           fn t ->
             uri = "rinto://case/#{case_id}"
             resource_value(base, t, uri, uri)
           end}
        ] do
      view = reader.(token)
      pending_row = Enum.find(view["facts"], &(&1["id"] == pending_fact))

      assert %{
               "revision_id" => ^pending_fact_rev,
               "status" => "pending",
               "content_source" => "dedicated",
               "title" => "Pending Dedicated Fact",
               "markdown" => "Pending fact body"
             } = pending_row

      refute Map.has_key?(pending_row, "document_id")
    end

    tmpl_view =
      resource_value(base, tmpl_d_token, "rinto://case/#{case_id}", "rinto://case/#{case_id}")

    assert [
             %{
               "id" => ^pending_habit,
               "revision_id" => ^pending_habit_rev,
               "status" => "pending",
               "content_source" => "dedicated",
               "title" => "Pending Dedicated Habit",
               "markdown" => "Pending habit body"
             }
           ] = tmpl_view["habits"]

    # Default fact-show / rinto://fact/{id} still returns 404 on pending-only,
    # while include_revisions=true + C returns cases on both pending-only and confirmed.
    assert tool_error(call(base, show_d_token, "fact-show", %{id: pending_fact})) =~ "not_found"

    assert %{"error" => %{"data" => %{"fastestmcp" => %{"code" => "not_found"}}}} =
             rpc_body(
               mcp(base, tmpl_d_token, "resources/read", %{
                 "uri" => "rinto://fact/#{pending_fact}"
               }).body
             )

    pending_uri = "rinto://fact/#{pending_fact}?include_revisions=true"

    assert %{
             "revisions" => [%{"revision_id" => ^pending_fact_rev}],
             "cases" => [%{"id" => ^case_id, "markdown" => "Case body"}]
           } = resource_value(base, tmpl_d_token, pending_uri, pending_uri)

    assert %{
             "revisions" => [%{"revision_id" => ^pending_fact_rev}],
             "cases" => [%{"id" => ^case_id, "markdown" => "Case body"}]
           } =
             value(
               call(base, show_d_token, "fact-show", %{
                 id: pending_fact,
                 include_revisions: true
               })
             )

    # Immediate C and D revocation on an existing legacy 2025-11-25 session
    {revokable_id, revokable_token} =
      seed_grant(agent, ~w(tool:fact-show tool:case-show))

    opts = legacy_session(base, revokable_token)
    session = Keyword.fetch!(opts, :session)

    try do
      first =
        mcp(
          base,
          revokable_token,
          "tools/call",
          %{"name" => "fact-show", "arguments" => %{id: dual_fact}},
          opts
        )

      assert %{"revision_id" => ^dual_rev_a, "cases" => [%{"id" => ^case_id}]} = value(first)

      # Revoke C (keep D) via management API -> next call on the SAME session immediately omits cases
      {catalog, row} = snapshot(base, revokable_id)

      assert %{status: 200} =
               web(
                 base,
                 :patch,
                 @management <> "/" <> revokable_id,
                 edit(catalog, row, ["tool:fact-show"])
               )

      second =
        mcp(
          base,
          revokable_token,
          "tools/call",
          %{"name" => "fact-show", "arguments" => %{id: dual_fact}},
          opts
        )

      second_data = value(second)
      assert second_data["revision_id"] == dual_rev_a
      refute Map.has_key?(second_data, "cases")

      # Revoke D -> next call on the SAME session is immediately rejected
      {catalog2, row2} = snapshot(base, revokable_id)

      assert %{status: 200} =
               web(base, :patch, @management <> "/" <> revokable_id, edit(catalog2, row2, []))

      third =
        mcp(
          base,
          revokable_token,
          "tools/call",
          %{"name" => "fact-show", "arguments" => %{id: dual_fact}},
          opts
        )

      assert %{"error" => _} = rpc_body(third.body)
    after
      Req.delete(base <> "/mcp",
        headers: [
          {"authorization", "Bearer #{revokable_token}"},
          {"mcp-protocol-version", @legacy},
          {"mcp-session-id", session}
        ],
        retry: false
      )
    end

    # Unlink via D (template) succeeds cleanly
    assert %{"changed" => true} =
             value(
               call(base, tmpl_d_token, "case-unlink_fact", %{
                 id: case_id,
                 target_id: pending_fact
               })
             )

    assert %{"changed" => true} =
             value(
               call(base, tmpl_d_token, "case-unlink_habit", %{
                 id: case_id,
                 target_id: pending_habit
               })
             )
  end

  test "legacy SSE POST delivers the 2,170,026 B single paragraph across Case, Habit, and Fact tools under configured replay limits",
       %{base: base} do
    max_stream_bytes = 16 * 1024 * 1024
    max_total_bytes = 256 * 1024 * 1024

    assert {:ok, runtime} = ServerRuntime.fetch(All)
    assert runtime.config.sse_replay_max_stream_bytes == max_stream_bytes
    assert runtime.config.sse_replay_max_total_bytes == max_total_bytes
    assert runtime.runtime_quota.limits.sse_replay_bytes == max_total_bytes

    actor = insert(:multica_agent)
    audit = %{actor_id: actor.id, channel: "mcp"}
    {fact_id, fact_revision} = skill_source(Facts, audit, "Short linked fact")
    {habit_id, habit_revision} = skill_source(Habits, audit, "Short linked habit")

    unit = "字🙂\""
    size = 2_170_026
    available = size - byte_size("终")

    markdown =
      String.duplicate(unit, div(available, byte_size(unit))) <>
        String.duplicate("Z", rem(available, byte_size(unit))) <> "终"

    assert byte_size(markdown) == size
    refute String.contains?(markdown, "\n")

    assert %{status: 201, body: %{"id" => case_id, "revision_id" => case_revision}} =
             web(base, :post, "/api/v1/cases", %{
               request_id: UUIDv7.generate(),
               title: "Large SSE Replay Case",
               markdown: markdown
             })

    assert %{status: 200} = web(base, :put, "/api/v1/cases/#{case_id}/facts/#{fact_id}")
    assert %{status: 200} = web(base, :put, "/api/v1/cases/#{case_id}/habits/#{habit_id}")

    {_, token} = seed_grant(actor, ~w(tool:case-show tool:habit-show tool:fact-show))
    opts = legacy_session(base, token) ++ [extra_headers: [{"accept-encoding", "identity"}]]
    session = Keyword.fetch!(opts, :session)

    try do
      assert {:ok, session_pid} = MCPRegistry.lookup_session(All, session)
      %{replay: replay} = :sys.get_state(session_pid)
      assert replay.max_stream_bytes == max_stream_bytes
      assert replay.max_total_bytes == max_total_bytes

      for {tool, id, verify} <- [
            {"case-show", case_id,
             fn data ->
               assert data["revision_id"] == case_revision
               assert data["markdown"] == markdown
               assert String.ends_with?(data["markdown"], "终")
               assert [%{"id" => ^fact_id, "revision_id" => ^fact_revision}] = data["facts"]
               assert [%{"id" => ^habit_id, "revision_id" => ^habit_revision}] = data["habits"]
             end},
            {"habit-show", habit_id,
             fn data ->
               assert data["revision_id"] == habit_revision

               assert [
                        %{
                          "id" => ^case_id,
                          "revision_id" => ^case_revision,
                          "markdown" => ^markdown
                        }
                      ] = data["cases"]
             end},
            {"fact-show", fact_id,
             fn data ->
               assert data["revision_id"] == fact_revision

               assert [
                        %{
                          "id" => ^case_id,
                          "revision_id" => ^case_revision,
                          "markdown" => ^markdown
                        }
                      ] = data["cases"]
             end}
          ] do
        response =
          mcp(base, token, "tools/call", %{"name" => tool, "arguments" => %{id: id}}, opts)

        assert %{status: 200, headers: %{"content-type" => ["text/event-stream"]}, body: body} =
                 response

        assert is_binary(body)
        assert byte_size(body) > 4 * 1024 * 1024
        assert %{"result" => %{"content" => [%{"text" => text}]} = result} = rpc_body(body)
        refute result["isError"]
        decoded = JSON.decode!(text)
        assert result["structuredContent"] == decoded
        verify.(decoded)
      end

      %{replay: after_replay} = :sys.get_state(session_pid)
      assert after_replay.total_bytes > 12 * 1024 * 1024
    after
      Req.delete(base <> "/mcp",
        headers: [
          {"authorization", "Bearer #{token}"},
          {"mcp-protocol-version", @legacy},
          {"mcp-session-id", session}
        ],
        retry: false
      )
    end
  end

  test "Case writers can bind their own attachments with the canonical download grant", %{
    base: base
  } do
    configure_case_upload_fixture()
    writer = insert(:multica_agent)

    {_, template_writer} =
      seed_grant(writer, [
        "tool:case-register",
        "tool:case-update",
        "resource_template:rinto://case/{id}",
        @download_grant
      ])

    {_, show_writer} =
      seed_grant(writer, ["tool:case-show", "tool:case-update", @download_grant])

    first = stage_case_attachment(writer)
    expect_case_promotion(Key.from_record(first), 200)
    block = "## Evidence\n\n#{case_attachment_link(first)}\n\n"
    attrs = case_registration(block <> block)

    assert %{"id" => id, "revision_id" => revision, "replayed" => false} =
             value(call(base, template_writer, "case-register", attrs))

    assert %Attachment{actor_id: writer_id} = Repo.get!(Attachment, first.id)
    assert writer_id == writer.id
    refute Repo.get(Upload, first.id)

    uri = "rinto://case/#{id}?scope=content"

    assert %{
             "blocks" => [
               %{"block_id" => left, "content" => ^block},
               %{"block_id" => right, "content" => ^block}
             ]
           } =
             resource_value(base, template_writer, uri, uri)

    second = stage_case_attachment(writer)
    expect_case_promotion(Key.from_record(second), 200)
    revised = "## Evidence\n\n#{case_attachment_link(second)}\n\n"
    edit = case_revision_input(id, revision, right, revised)

    assert %{"id" => ^id, "revision_id" => updated, "changed" => true} =
             value(call(base, template_writer, "case-update", edit))

    assert %Attachment{actor_id: ^writer_id} = Repo.get!(Attachment, second.id)
    refute Repo.get(Upload, second.id)

    assert %{
             "blocks" => [
               %{"block_id" => ^left, "content" => ^block},
               %{"block_id" => ^right, "content" => ^revised}
             ]
           } =
             value(call(base, show_writer, "case-show", %{id: id, scope: "content"}))

    assert %{"id" => ^id, "revision_id" => revised_again, "changed" => true} =
             value(
               call(
                 base,
                 show_writer,
                 "case-update",
                 case_revision_input(id, updated, right, revised <> "Clarified.")
               )
             )

    refute revised_again == updated
  end

  test "Case write grants do not supply attachment authority or ownership", %{base: base} do
    writer = insert(:multica_agent)
    {_, limited} = seed_grant(writer, ~w(tool:case-register tool:case-show tool:case-update))
    {_, authorized} = seed_grant(writer, ["tool:case-register", @download_grant])
    attachment = insert(:attachment, extension: "pdf")
    holder = insert(:multica_agent)
    foreign_upload = stage_case_attachment(holder)
    before = case_write_counts()

    assert tool_error(
             call(
               base,
               limited,
               "case-register",
               case_registration(case_attachment_link(attachment))
             )
           ) =~
             "validation_error"

    assert tool_error(
             call(
               base,
               authorized,
               "case-register",
               case_registration(case_attachment_link(foreign_upload))
             )
           ) =~
             "attachment_not_found"

    assert case_write_counts() == before
    assert Repo.get!(Upload, foreign_upload.id).actor_id == holder.id
    refute Repo.get(Attachment, foreign_upload.id)

    assert %{"id" => id, "revision_id" => revision} =
             value(call(base, limited, "case-register", case_registration("Original")))

    assert %{"blocks" => [%{"block_id" => block}]} =
             value(call(base, limited, "case-show", %{id: id, scope: "content"}))

    assert tool_error(
             call(
               base,
               limited,
               "case-update",
               case_revision_input(id, revision, block, case_attachment_link(attachment))
             )
           ) =~
             "validation_error"

    assert %{"revision_id" => ^revision, "markdown" => "Original"} =
             value(call(base, limited, "case-show", %{id: id}))

    assert %{"error" => _} =
             rpc_body(
               call(base, limited, @download, %{uri: "rinto://attachment/#{attachment.id}.pdf"}).body
             )
  end

  test "failed Case attachment promotion rolls back creation and correction", %{base: base} do
    configure_case_upload_fixture()
    writer = insert(:multica_agent)

    {_, token} =
      seed_grant(writer, [
        "tool:case-register",
        "tool:case-update",
        "tool:case-show",
        @download_grant
      ])

    upload = stage_case_attachment(writer)
    attrs = case_registration(case_attachment_link(upload))
    counts = case_write_counts()

    expect_case_promotion(Key.from_record(upload), 500)
    assert tool_error(call(base, token, "case-register", attrs)) =~ "storage_failed"
    assert case_write_counts() == counts
    assert Repo.get!(Upload, upload.id) == upload
    refute Repo.get(Attachment, upload.id)

    refute Repo.exists?(
             from(r in "knowledge_requests",
               where:
                 r.operation == "case_document_register" and r.request_id == ^attrs.request_id
             )
           )

    assert %{"id" => id, "revision_id" => revision} =
             value(call(base, token, "case-register", case_registration("Original")))

    assert %{"blocks" => [%{"block_id" => block}]} =
             value(call(base, token, "case-show", %{id: id, scope: "content"}))

    case_before = Repo.get!(Case, id)
    counts = case_write_counts()
    expect_case_promotion(Key.from_record(upload), 500)

    assert tool_error(
             call(
               base,
               token,
               "case-update",
               case_revision_input(id, revision, block, case_attachment_link(upload))
             )
           ) =~
             "storage_failed"

    assert case_write_counts() == counts
    assert Repo.get!(Case, id) == case_before
    assert Repo.get!(Upload, upload.id) == upload
    refute Repo.get(Attachment, upload.id)

    assert %{"revision_id" => ^revision, "markdown" => "Original"} =
             value(call(base, token, "case-show", %{id: id}))
  end

  defp configure_case_upload_fixture do
    Req.Test.set_req_test_to_shared()
    Req.Test.verify_on_exit!()
    previous = Application.fetch_env(:rinto_pmo, :attachment_direct_upload)
    Application.put_env(:rinto_pmo, :attachment_direct_upload, DirectUploadFixture)

    on_exit(fn ->
      case previous do
        {:ok, adapter} -> Application.put_env(:rinto_pmo, :attachment_direct_upload, adapter)
        :error -> Application.delete_env(:rinto_pmo, :attachment_direct_upload)
      end
    end)
  end

  defp stage_case_attachment(actor) do
    Repo.insert!(%Upload{
      actor_id: actor.id,
      content_type: "application/pdf",
      extension: "pdf",
      bind_expires_at: DateTime.add(DateTime.utc_now(), 600)
    })
  end

  defp expect_case_promotion(key, status) do
    Req.Test.expect(Storage, fn conn ->
      assert %{method: "HEAD", path_info: ["test-bucket", "attachment-uploads", ^key]} = conn
      fixture_attachment_head(conn, "application/pdf")
    end)

    Req.Test.expect(Storage, fn conn ->
      assert %{method: "PUT", path_info: ["test-bucket", "attachments", ^key]} = conn
      assert get_req_header(conn, "x-fixture-identity") == ["fixture-etag"]
      send_resp(conn, status, "")
    end)

    if status == 200 do
      Req.Test.expect(Storage, fn conn ->
        assert %{method: "HEAD", path_info: ["test-bucket", "attachments", ^key]} = conn

        conn
        |> put_resp_header("x-fixture-source", "fixture-etag")
        |> fixture_attachment_head("application/octet-stream")
      end)
    end
  end

  defp fixture_attachment_head(conn, content_type) do
    conn
    |> put_resp_header("content-length", "3")
    |> put_resp_header("content-type", content_type)
    |> put_resp_header("etag", "fixture-etag")
    |> send_resp(200, "")
  end

  defp case_attachment_link(attachment),
    do: "[Attachment](rinto://attachment/#{Key.from_record(attachment)})"

  defp case_registration(markdown),
    do: %{request_id: UUIDv7.generate(), title: "Case", markdown: markdown}

  defp case_revision_input(id, revision, block, content),
    do: %{
      id: id,
      base_revision_id: revision,
      block_ops: [%{op: "update", block_id: block, content: content}]
    }

  defp case_write_counts do
    Enum.map(
      [Case, Document, DocumentRevision, DocumentBlock, RevisionEvent],
      &Repo.aggregate(&1, :count)
    )
  end

  defp bind_long_label(id, n) do
    {:ok, label} = RintoPMO.PropertyFixture.label("boundary-#{n}", String.duplicate("x", 128))
    assert {:ok, _} = Labels.bind(:fact, id, {:id, label.id})
    label.id
  end

  defp pad_labels(ids, count) do
    Repo.update_all(from(l in RintoPMO.Knowledge.Label, where: l.id in ^ids),
      set: [value: String.duplicate("x", count)]
    )
  end

  test "details, resources and Skill exports bypass list budgets", %{base: base} do
    agent = insert(:multica_agent)
    audit = %{actor_id: agent.id, channel: "mcp"}
    {fact, _} = skill_source(Facts, audit, "Fact")
    {habit, _} = skill_source(Habits, audit, "Habit")

    grants =
      ~w(tool:skill-create tool:skill-show tool:skill-export tool:skill-list tool:fact-list tool:habit-list)

    {_, token} = seed_grant(agent, grants ++ Enum.map(~w(skill fact habit), &resource_grant/1))
    body = String.duplicate("a", 20_480)
    text = String.duplicate("\"\n", 40_000)
    # Leave room for the legacy transport's 4 MiB serialized SSE replay event.
    files =
      for i <- 100..164,
          do: %{
            "path" => "#{i}",
            "content" => if(i < 104, do: String.duplicate("x", 80_000), else: "")
          }

    input = %{name: "N", summary: "S", body: body, files: files}
    %{"id" => id, "revision_id" => old} = value(call(base, token, "skill-create", input))
    append = Map.merge(input, %{skill_id: id, base_revision_id: old, body: text})
    %{"revision_id" => latest} = value(call(base, token, "skill-create", append))
    key = RintoPMOWeb.KnowledgeAPI
    budget = Application.fetch_env!(:rinto_pmo_web, key)
    on_exit(fn -> Application.put_env(:rinto_pmo_web, key, budget) end)

    for limit <- [:skill_client_bytes, :skill_server_bytes] do
      Application.put_env(:rinto_pmo_web, key, Keyword.put(budget, limit, 1))

      for tool <- ~w(skill-list fact-list habit-list) do
        assert tool_error(call(base, token, tool)) =~ "knowledge_result_too_large"
      end

      for uri <- ["rinto://fact/#{fact}", "rinto://habit/#{habit}"] do
        assert %{"revision_id" => _} = resource_value(base, token, uri, uri)
      end
    end

    Application.put_env(:rinto_pmo_web, key, Keyword.put(budget, :skill_client_bytes, 1))

    for opts <- [[version: @modern], legacy_session(base, token)] do
      read = fn name, args ->
        response = mcp(base, token, "tools/call", %{"name" => name, "arguments" => args}, opts)
        value(%{response | body: rpc_body(response.body)})
      end

      current = read.("skill-show", %{id: id})
      assert %{"body" => ^text, "revision_id" => ^latest, "files" => ^files} = current
      uri = "rinto://skill/#{id}"
      assert resource_value(base, token, uri, uri, opts) == current
      detail = read.("skill-show", %{id: id, include_revisions: true})
      history = uri <> "?include_revisions=true"
      assert resource_value(base, token, history, history, opts) == detail

      assert [%{"files" => ^files, "body" => ^text}, %{"files" => ^files, "body" => ^body}] =
               detail["revisions"]

      before = skill_snapshot()
      markdown = "---\nname: \"N\"\ndescription: S\n---\n" <> text
      assert %{"content" => ^markdown} = read.("skill-export", %{id: id})
      assert %{"content_base64" => archive} = read.("skill-export", %{id: id, format: "archive"})

      assert {:ok, [{~c"SKILL.md", ^markdown} | entries]} =
               :zip.extract(Base.decode64!(archive), [:memory])

      assert entries == Enum.map(files, &{String.to_charlist(&1["path"]), &1["content"]})
      assert skill_snapshot() == before
    end
  end

  test "Skill discovery, exact-source revisions and stable label bindings over /mcp", %{
    base: base
  } do
    agent = insert(:multica_agent)
    audit = %{actor_id: agent.id, channel: "mcp"}

    names =
      ~w(skill-create skill-list skill-show skill-export skill-bind_label skill-unbind_label)

    {_, token} = seed_grant(agent, Enum.map(names, &"tool:#{&1}"))
    assert names(mcp(base, token, "tools/list")) == Enum.sort(names)

    {fact, fr} = skill_source(Facts, audit, "original fact")
    {habit, hr} = skill_source(Habits, audit, "original preference")

    sources = [
      %{source_id: fact, source_revision_id: fr},
      %{source_id: habit, source_revision_id: hr}
    ]

    first = %{
      name: "Shared name",
      summary: "First summary",
      body: "Original body",
      sources: sources
    }

    broken = %{first | sources: [hd(sources), %{source_id: fact, source_revision_id: hr}]}
    assert tool_error(call(base, token, "skill-create", broken)) =~ "skill_source_conflict"
    assert Repo.aggregate(Skill, :count) == 0
    assert Repo.aggregate(SkillRevision, :count) == 0
    assert Repo.aggregate(SkillRevisionSource, :count) == 0

    assert %{"id" => id, "revision_id" => r1, "content_seq" => 1} =
             value(call(base, token, "skill-create", first))

    assert %{"revision_id" => ^r1, "body" => "Original body"} =
             value(call(base, token, "skill-show", %{id: id}))

    assert %{"id" => other, "revision_id" => other_revision} =
             value(call(base, token, "skill-create", first))

    assert other != id
    assert other_revision != r1

    assert {:ok, %{"revision_id" => newer}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{
                 id: fact,
                 base_revision_id: fr,
                 statement: "New fact",
                 request_id: "skill-revise-fact"
               },
               audit
             )

    assert {:ok, _} =
             Facts.confirm(
               %{id: fact, revision_id: newer, expected_current_revision_id: fr},
               audit
             )

    append = %{
      skill_id: id,
      base_revision_id: r1,
      name: first.name,
      summary: "New summary",
      body: "New body",
      sources: [%{source_id: fact, source_revision_id: newer}]
    }

    assert tool_error(
             call(base, token, "skill-create", Map.put(append, :sources, broken.sources))
           ) =~
             "skill_source_conflict"

    assert %{"id" => ^id, "revision_id" => r2, "content_seq" => 2} =
             value(call(base, token, "skill-create", append))

    assert tool_error(call(base, token, "skill-create", append)) =~ "skill_revision_conflict"
    assert Repo.get!(Skill, id).current_revision_id == r2
    assert Repo.aggregate(SkillRevision, :count) == 3
    assert Repo.aggregate(SkillRevisionSource, :count) == 5

    current = value(call(base, token, "skill-show", %{id: id}))

    assert %{
             "revision_id" => ^r2,
             "body" => "New body",
             "sources" => [%{"source_revision_id" => ^newer}]
           } = current

    refute Map.has_key?(current, "revisions")

    assert %{
             "revisions" => [
               %{"revision_id" => ^r2},
               %{"revision_id" => ^r1, "body" => "Original body", "sources" => history_sources}
             ]
           } = value(call(base, token, "skill-show", %{id: id, include_revisions: true}))

    assert Enum.sort_by(history_sources, & &1["type"]) == [
             %{"type" => "fact", "source_id" => fact, "source_revision_id" => fr},
             %{"type" => "habit", "source_id" => habit, "source_revision_id" => hr}
           ]

    # Existing management reads still see the effective Skill; old confirmation
    # cannot mutate its versioned content or mark it back into review.
    assert {:ok, %{body: "New body", approved: true, approved_at: nil}} = Skills.show(id, true)
    assert {:error, :not_found} = Skills.confirm(%{id: id, expected_content_seq: 2}, audit)

    import Ecto.Query, only: [from: 2]

    assert [_, _] =
             receipts =
             Repo.all(
               from(r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^id))
             )

    for receipt <- receipts do
      refute Map.has_key?(receipt.payload, "confirmation")
      assert {:ok, card} = KnowledgeCard.render(receipt, "delivery")
      assert [_, summary, button] = card.body.elements
      assert summary.text.content == append.summary
      assert [%{type: "open_url"}] = button.behaviors
      refute String.contains?(Jason.encode!(card), ["knowledge_confirm", "callback"])
    end

    assert {:ok, a} = RintoPMO.PropertyFixture.label("scope", "A")
    assert {:ok, b} = RintoPMO.PropertyFixture.label("scope", "B")
    catalog = Labels.list()

    for {skill, label} <- [{id, a.id}, {id, a.id}, {id, b.id}, {other, a.id}] do
      assert %{"id" => ^label} =
               value(call(base, token, "skill-bind_label", %{id: skill, label_id: label}))
    end

    filters = %{label_ids: [a.id, b.id, a.id]}

    assert [%{"id" => ^id, "revision_id" => ^r2, "summary" => "New summary"} = row] =
             value(call(base, token, "skill-list", filters))

    refute Map.has_key?(row, "body")

    for filter <- [%{}, Map.put(filters, :label_match, "any")] do
      rows = value(call(base, token, "skill-list", filter))
      assert MapSet.new(rows, & &1["id"]) == MapSet.new([id, other])
      assert length(rows) == 2
      refute Enum.any?(rows, &Map.has_key?(&1, "body"))
    end

    link = %{id: id, label_id: b.id}
    assert %{"unbound" => true} = value(call(base, token, "skill-unbind_label", link))
    assert %{"unbound" => false} = value(call(base, token, "skill-unbind_label", link))
    assert [] = value(call(base, token, "skill-list", filters))
    assert Labels.list() == catalog

    assert %{"revision_id" => ^r2, "labels" => [%{"id" => bound}]} =
             value(call(base, token, "skill-show", %{id: id}))

    assert bound == a.id
    assert Repo.aggregate(SkillRevision, :count) == 3
  end

  test "skill-prepare is an independently issued text-only grant", %{base: base} do
    agent = insert(:multica_agent)
    audit = %{actor_id: agent.id, channel: "mcp"}
    {fact, fr} = skill_source(Facts, audit, "private Fact fixture")
    {habit, hr} = skill_source(Habits, audit, "private Habit fixture")
    missing = UUIDv7.generate()

    arguments = %{
      "sources" =>
        JSON.encode!([
          %{source_id: fact, source_revision_id: fr},
          %{source_id: habit, source_revision_id: hr},
          %{source_id: fact, source_revision_id: missing}
        ])
    }

    prompt = %{"name" => "skill-prepare", "arguments" => arguments}

    assert %{status: 201, body: %{"token" => token, "credential" => %{"id" => token_id}}} =
             web(base, :post, @management, %{
               actor_id: agent.id,
               capability_keys: ["prompt:prepare_skill"]
             })

    assert %{body: %{"result" => %{"capabilities" => capabilities}}} =
             mcp(base, token, "server/discover")

    assert Map.has_key?(capabilities, "prompts")
    refute Map.has_key?(capabilities, "tools")
    refute Map.has_key?(capabilities, "resources")
    assert names(mcp(base, token, "tools/list")) == []

    assert %{body: %{"result" => %{"prompts" => [%{"name" => "skill-prepare"}]}}} =
             mcp(base, token, "prompts/list")

    assert %{body: %{"result" => %{"messages" => [%{"content" => %{"text" => instructions}}]}}} =
             mcp(base, token, "prompts/get", prompt)

    for revision <- [fr, hr, missing], do: assert(instructions =~ revision)
    assert instructions =~ "不能以当前版或其他版代替"
    assert instructions =~ "不自动保存或打标"
    assert instructions =~ "rinto://fact/{id}?include_revisions=true"
    assert instructions =~ "rinto://habit/{id}?include_revisions=true"
    assert instructions =~ "fact-show 或 habit-show"
    refute instructions =~ "Habit 读取仍未开放"

    for {type, id, revision} <- [{"fact", fact, fr}, {"habit", habit, hr}] do
      uri = "rinto://#{type}/#{id}?include_revisions=true"
      assert resource_error(base, token, uri) == {-31_000, "Resource unavailable"}
      {_, reader} = seed_grant(agent, [resource_grant(type)])

      assert %{"revisions" => [%{"revision_id" => ^revision}]} =
               resource_value(base, reader, uri, uri)
    end

    refute instructions =~ "private Fact fixture"
    refute instructions =~ "private Habit fixture"
    assert Repo.aggregate(Skill, :count) == 0

    unavailable = rejection(call(base, token, "unregistered_tool"))
    assert rejection(call(base, token, "fact-show", %{id: fact})) == unavailable
    assert rejection(call(base, token, "habit_show", %{id: habit})) == unavailable

    assert rejection(call(base, token, "skill-create", %{name: "N", summary: "S", body: "B"})) ==
             unavailable

    assert rejection(call(base, token, "skill-prepare", arguments)) == unavailable

    hidden_names =
      ~w(skill_confirm skill_label_bind skill_label_list skill_label_unbind skill_list
                      skill_review_source skill_show skill_submit skill_update habit_show review_list)

    {_, historical} =
      seed_grant(agent, ["prompt:review_habit_candidates" | Enum.map(hidden_names, &"tool:#{&1}")])

    {_, read_only} = seed_grant(agent, ["tool:skill-show"])
    assert names(mcp(base, historical, "tools/list")) == []

    for name <- hidden_names, do: assert(rejection(call(base, historical, name)) == unavailable)

    for credential <- [historical, read_only] do
      assert %{body: %{"result" => %{"prompts" => []}}} = mcp(base, credential, "prompts/list")

      assert rejection(mcp(base, credential, "prompts/get", prompt)) ==
               rejection(mcp(base, credential, "prompts/get", %{"name" => "unknown"}))
    end

    assert %{status: 204} = web(base, :delete, @management <> "/" <> token_id)
    assert %{status: 401} = mcp(base, token, "prompts/get", prompt)
    assert Repo.aggregate(Skill, :count) == 0
  end

  defp skill_source(context, audit, statement) do
    key = if context == Facts, do: "fact_id", else: "habit_id"

    assert {:ok, %{^key => id, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               context,
               %{subject: "Source fixture", statement: statement, request_id: UUIDv7.generate()},
               audit
             )

    assert {:ok, _} =
             context.confirm(
               %{id: id, revision_id: revision, expected_current_revision_id: nil},
               audit
             )

    {id, revision}
  end

  test "retired and unknown MCP subpaths return 404 even with a valid token", %{base: base} do
    agent = insert(:multica_agent)
    {_id, token} = seed_grant(agent, ["tool:task_list"])

    for path <- ~w(/mcp/all /mcp/architect /mcp/pm /mcp/dev /mcp/unknown) do
      assert %{status: 404} = mcp(base, token, "tools/list", %{}, path: path)
    end
  end

  test "catalogue grants never imply one another or binding rights", %{base: base} do
    agent = insert(:multica_agent)
    {id, old} = seed_grant(agent, [])

    Repo.get!(Credential, id)
    |> Ecto.Changeset.change(capability_keys: ~w(tool:label-create tool:label-cleanup))
    |> Repo.update!()

    assert names(mcp(base, old, "tools/list")) == []
    assert %{body: catalog} = web(base, :get, @management <> "/catalog")

    for name <-
          ~w(label-create label-cleanup property-cleanup requirement-bind_label requirement-unbind_label) do
      refute JSON.encode!(catalog) =~ name
    end

    for name <- ~w(label-list property-list property-write),
        do: assert(JSON.encode!(catalog) =~ name)

    unknown = rejection(call(base, old, "unregistered_tool"))

    for name <- ~w(label-create label-cleanup property-cleanup property-write property-list) do
      assert rejection(call(base, old, name)) == unknown
    end

    for grant <- ~w(property-list label-list property-write fact-bind_label) do
      {_, token} = seed_grant(agent, ["tool:" <> grant])
      assert names(mcp(base, token, "tools/list")) == [grant]

      for denied <-
            ~w(property-list label-list property-write fact-bind_label document-bind_label) --
              [grant] do
        assert rejection(call(base, token, denied)) == unknown
      end
    end
  end

  test "property-list distinguishes a missing ID from a mismatched name", %{base: base} do
    {_, reader} = seed_grant(insert(:multica_agent), ["tool:property-list"])
    {:ok, %{property_id: key, id: option}} = RintoPMO.PropertyFixture.label("Platform", "Web")
    {:ok, _} = RintoPMO.PropertyFixture.label("Other", "Mobile")
    list = fn args -> call(base, reader, "property-list", args) end

    assert %{
             "properties" => [
               %{"id" => ^key, "name" => "platform", "options" => [%{"id" => ^option}]}
             ]
           } =
             value(list.(%{property_id: key, name: " Platform "}))

    for name <- ["Other", "missing"] do
      response = list.(%{property_id: key, name: name})
      refute response.body["result"]["isError"]
      assert %{"properties" => []} = value(response)
    end

    missing = UUIDv7.generate()
    assert tool_error(list.(%{property_id: missing, name: "Platform"})) =~ "404 (not_found)"
    assert tool_error(list.(%{property_id: missing})) =~ "404 (not_found)"
    assert tool_error(list.(%{property_id: key, name: "  "})) =~ "422 (validation_error)"
  end

  test "label-list returns the same dictionary in text and structured content", %{base: base} do
    {_, token} = seed_grant(insert(:multica_agent), ["tool:label-list"])
    {:ok, project} = RintoPMO.PropertyFixture.label("project", "pmo")
    {:ok, scope} = RintoPMO.PropertyFixture.label("scope", "pmo")
    {:ok, general} = RintoPMO.PropertyFixture.label("scope", "general")

    single = %{"project" => %{"pmo" => project.id}}
    all = Map.put(single, "scope", %{"pmo" => scope.id, "general" => general.id})

    for opts <- [[version: @modern], legacy_session(base, token)],
        {args, expected} <- [
          {%{}, all},
          {%{k: " Project ", v: "PMO"}, single},
          {%{k: "missing"}, %{}}
        ] do
      params = %{"name" => "label-list", "arguments" => args}
      assert %{status: 200, body: body} = mcp(base, token, "tools/call", params, opts)
      assert %{"result" => result} = rpc_body(body)
      refute result["isError"]
      assert [%{"type" => "text", "text" => text}] = result["content"]
      assert JSON.decode!(text) == expected
      assert result["structuredContent"] == expected
    end
  end

  test "label-list rejects unknown parameters and unauthenticated requests", %{base: base} do
    {id, token} = seed_grant(insert(:multica_agent), ["tool:label-list"])

    for args <- [%{view: "full"}, %{compact: true}, %{version: 1}] do
      assert {200, -32_602} = rejection(call(base, token, "label-list", args))
    end

    assert %{status: 204} = web(base, :delete, @management <> "/" <> id)

    for invalid <- [nil, "invalid", token] do
      assert %{status: 401} = call(base, invalid, "label-list")
    end
  end

  test "REST and MCP round-trip normalized values using the actual database locale", %{base: base} do
    {_, token} =
      seed_grant(
        insert(:multica_agent),
        ~w(tool:property-write tool:property-list tool:label-list)
      )

    for {name, option} <- [
          {"\u00A0　 Platform \t", " Web "},
          {String.duplicate("İ", 128), String.duplicate("İ", 256)},
          {String.duplicate("Ⱥ", 64), "A"},
          {"Value", String.duplicate("Ⱥ", 128)},
          {String.pad_trailing("Raw", 4096), String.pad_leading("Limit", 4096)}
        ] do
      %{rows: [[key, val, true, true]]} =
        Repo.query!(
          "SELECT lower($1::text), lower($2::text), lower(lower($1)) = lower($1), lower(lower($2)) = lower($2)",
          [String.trim(name), String.trim(option)]
        )

      params = %{name: name, options: [%{value: option}]}
      write = Map.put(params, :action, "create")

      if byte_size(key) <= 128 and byte_size(val) <= 256 do
        assert %{
                 "property" =>
                   %{"name" => ^key, "options" => [%{"value" => ^val, "id" => id}]} = current
               } =
                 value(call(base, token, "property-write", write))

        assert %{"properties" => [^current]} =
                 value(call(base, token, "property-list", %{name: name}))

        assert value(call(base, token, "label-list", %{k: name, v: option})) ==
                 %{key => %{val => id}}

        assert %{body: %{"data" => [^current]}} =
                 web(base, :get, "/api/v1/properties?" <> URI.encode_query(%{name: name}))

        row = Map.put(hd(current["options"]), "name", key)

        assert %{body: [^row]} =
                 web(base, :get, "/api/v1/labels?" <> URI.encode_query(%{k: name, v: option}))

        assert %{status: 409} = web(base, :post, "/api/v1/properties", params)
      else
        assert %{status: 422} = web(base, :post, "/api/v1/properties", params)
        assert %{"code" => "validation_error"} = value(call(base, token, "property-write", write))
        if byte_size(key) > 128, do: invalid_filter(base, token, "property-list", %{name: name})
        invalid_filter(base, token, "label-list", %{k: name, v: option})
      end
    end
  end

  test "omission is not blank text and raw byte limits precede trimming", %{base: base} do
    {_, token} =
      seed_grant(
        insert(:multica_agent),
        ~w(tool:property-write tool:property-list tool:label-list)
      )

    assert %{"properties" => []} = value(call(base, token, "property-list", %{name: nil}))
    assert value(call(base, token, "label-list", %{k: nil, v: nil})) == %{}
    invalid_filter(base, token, "label-list", %{v: "web"})

    for text <- ["", "   ", "\u00A0", "\u3000", String.pad_leading("x", 4097), "x\0"] do
      invalid_filter(base, token, "property-list", %{name: text})
      invalid_filter(base, token, "label-list", %{k: text})
      invalid_filter(base, token, "label-list", %{k: "topic", v: text})

      for params <- [%{name: text}, %{name: "topic", options: [%{value: text}]}] do
        assert %{status: 422} = web(base, :post, "/api/v1/properties", params)

        assert %{"code" => "validation_error"} =
                 value(call(base, token, "property-write", Map.put(params, :action, "create")))
      end
    end

    assert %{"properties" => []} = value(call(base, token, "property-list"))
  end

  defp invalid_filter(base, token, tool, args) do
    path = if tool == "property-list", do: "/api/v1/properties?", else: "/api/v1/labels?"

    assert %{status: 422, body: %{"error" => "validation_error"}} =
             web(base, :get, path <> URI.encode_query(args))

    assert %{
             "isError" => true,
             "content" => [%{"text" => "server returned 422 (validation_error)" <> _}]
           } =
             call(base, token, tool, args).body["result"]
  end

  test "property-write accepts exactly the value pairs distinct under PostgreSQL lower", %{
    base: base
  } do
    {_, token} = seed_grant(insert(:multica_agent), ["tool:property-write"])

    for other <- ["i", "i\u0307"] do
      %{rows: [[folded, collision]]} =
        Repo.query!("SELECT lower('İ'), lower('İ') = lower($1::text)", [other])

      args = %{
        action: "create",
        name: UUIDv7.generate(),
        options: [%{value: "İ"}, %{value: other}]
      }

      response = call(base, token, "property-write", args)

      if collision do
        assert response.body["result"]["isError"]
        assert value(response) == %{"code" => "validation_error"}
      else
        assert %{"property" => %{"options" => [%{"value" => ^folded}, %{"value" => ^other}]}} =
                 value(response)
      end
    end
  end

  test "property-write reveals only submitted fields and target version", %{base: base} do
    {_, token} = seed_grant(insert(:multica_agent), ["tool:property-write"])
    write = fn args -> call(base, token, "property-write", args) end
    create = %{action: "create", name: "Secret"}

    assert %{"property" => %{"id" => key, "lock_version" => 1, "options" => []}} =
             value(write.(create))

    assert %{"property" => %{}} = value(write.(%{create | name: "Other"}))
    assert value(write.(create)) == %{"code" => "property_name_conflict"}
    args = %{action: "update", property_id: key, expected_lock_version: 1}
    assert value(write.(Map.put(args, :name, "other"))) == %{"code" => "property_name_conflict"}

    empty = write.(Map.put(args, :options, []))
    refute JSON.encode!(empty.body) =~ "secret"

    assert value(empty) == %{
             "property_id" => key,
             "options" => [],
             "value_type" => "multi_select",
             "lock_version" => 2
           }

    stale = write.(Map.put(args, :name, "stale"))
    assert stale.body["result"]["isError"]
    refute JSON.encode!(stale.body) =~ "secret"

    assert value(stale) == %{
             "code" => "property_version_conflict",
             "property_id" => key,
             "current_lock_version" => 2
           }

    add = Map.merge(args, %{expected_lock_version: 2, options: [%{value: "Unsubmitted"}]})
    assert %{"options" => [%{"id" => option}]} = value(write.(add))
    update = %{args | expected_lock_version: 3}
    assert value(write.(Map.put(update, :options, []))) == %{"code" => "incomplete_option_set"}
    dup = [%{id: option, value: "one"}, %{id: option, value: "two"}]
    assert value(write.(Map.put(update, :options, dup))) == %{"code" => "validation_error"}

    for invalid <- [%{action: "delete"}, Map.put(update, :delete_option_ids, [option])] do
      assert write.(invalid).body["error"]
    end

    renamed = write.(Map.put(update, :name, "Renamed"))
    refute JSON.encode!(renamed.body) =~ "unsubmitted"

    assert value(renamed) == %{
             "property_id" => key,
             "name" => "renamed",
             "value_type" => "multi_select",
             "lock_version" => 4
           }

    {_, reader} = seed_grant(insert(:multica_agent), ["tool:property-list"])

    assert %{"properties" => [%{"name" => "renamed", "lock_version" => 4}]} =
             value(call(base, reader, "property-list", %{property_id: key}))
  end

  test "REST and MCP share the same document edges, ordering and stable label IDs", %{base: base} do
    {_, writer} = seed_grant(insert(:multica_agent), ["tool:property-write"])

    {_, binder} =
      seed_grant(insert(:multica_agent), [
        "tool:document-bind_label",
        "tool:document-unbind_label"
      ])

    doc = insert(:document_revision).document_id
    path = "/api/v1/documents/#{doc}/labels"

    assert %{
             status: 201,
             body: %{"data" => %{"id" => key, "options" => [%{"id" => a}, %{"id" => b}]}}
           } =
             web(base, :post, "/api/v1/properties", %{
               name: "Area",
               options: [%{value: "A"}, %{value: "Z"}]
             })

    assert %{status: 200, body: %{"data" => %{"id" => ^a}}} =
             web(base, :put, path <> "/" <> a, %{})

    link = %{document_id: doc, label_id: b}

    for _ <- 1..2 do
      assert value(call(base, binder, "document-bind_label", link)) == %{
               "name" => "area",
               "value" => "z",
               "id" => b
             }
    end

    edit = %{
      action: "update",
      property_id: key,
      expected_lock_version: 1,
      name: "Zone",
      options: [%{id: b, value: "Z"}, %{id: a, value: "A"}]
    }

    assert %{"property" => %{"lock_version" => 2}} =
             value(call(base, writer, "property-write", edit))

    assert %{
             body: %{
               "data" => [
                 %{"id" => ^b, "name" => "zone", "position" => 0},
                 %{"id" => ^a, "position" => 1}
               ]
             }
           } =
             web(base, :get, path)

    stub_with(RintoPMO.DocumentsMock, Documents)

    {_, reader} =
      seed_grant(insert(:multica_agent), ["tool:document-show", resource_grant("document")])

    labels = web(base, :get, path).body["data"]
    assert labels == value(call(base, reader, "document-show", %{document_id: doc}))["labels"]
    uri = "rinto://document/#{doc}"

    assert labels ==
             resource_value(base, reader, @release_origin <> "/documents/#{doc}", uri)["labels"]

    assert %{status: 204, body: ""} = web(base, :delete, path <> "/" <> a)
    assert %{"unbound" => true} == value(call(base, binder, "document-unbind_label", link))
    assert %{body: %{"data" => []}} = web(base, :get, path)

    assert %{status: 200, body: %{"data" => %{"id" => ^b}}} =
             web(base, :put, path <> "/" <> b, %{})
  end

  test "document label tools manage direct bindings over /mcp without changing the catalogue",
       %{base: base} do
    stub_with(RintoPMO.DocumentsMock, Documents)
    document_id = insert(:document_revision).document_id
    assert {:ok, %{id: label_id}} = RintoPMO.PropertyFixture.label("area", "API")
    assert {:ok, _unused_label} = RintoPMO.PropertyFixture.label("area", "Unused")
    args = %{document_id: document_id, label_id: label_id}
    label = %{"id" => label_id, "name" => "area", "value" => "api"}

    assert %{status: 201, body: %{"token" => token}} =
             web(base, :post, @management, %{
               actor_id: insert(:multica_agent).id,
               capability_keys: Enum.map(@document_label_tools, &"tool:#{&1}")
             })

    assert names(mcp(base, token, "tools/list")) == @document_label_tools
    assert [] == Documents.list_library_label_candidates()
    catalogue = Labels.list()
    {_, reader} = seed_grant(insert(:multica_agent), ["tool:document-show"])
    {_, address} = seed_grant(insert(:multica_agent), [resource_grant("document")])
    uri = "rinto://document/#{document_id}"
    show = fn -> value(call(base, reader, "document-show", %{document_id: document_id})) end
    assert show.()["labels"] == []

    for _ <- 1..2 do
      assert label == value(call(base, token, "document-bind_label", args))
    end

    label = Map.merge(label, %{"property_id" => hd(catalogue).property_id, "position" => 0})
    assert [label] == show.()["labels"]
    assert [label] == resource_value(base, address, uri, uri)["labels"]
    second = %{args | document_id: insert(:document_revision).document_id}
    assert %{"id" => ^label_id} = value(call(base, token, "document-bind_label", second))
    assert %{"unbound" => true} == value(call(base, token, "document-unbind_label", args))
    assert [%{id: ^label_id}] = Documents.list_library_label_candidates()
    assert %{"unbound" => true} == value(call(base, token, "document-unbind_label", second))
    assert %{"unbound" => false} == value(call(base, token, "document-unbind_label", args))
    assert [] == show.()["labels"]
    assert [] == Documents.list_library_label_candidates()
    assert Labels.list() == catalogue
  end

  test "document label tools keep the REST document scope and error semantics", %{base: base} do
    {_, token} =
      seed_grant(insert(:multica_agent), Enum.map(@document_label_tools, &"tool:#{&1}"))

    assert {:ok, %{id: label_id}} = RintoPMO.PropertyFixture.label("area", "Restricted")

    stub_with(RintoPMO.DocumentsMock, Documents)
    archived = insert(:document_revision).document
    artifact = insert(:document_revision).document
    assert {:ok, _} = Labels.bind(:document, archived.id, {:id, label_id})
    assert {:ok, _} = Labels.bind(:document, artifact.id, {:id, label_id})
    assert {:ok, _} = Documents.archive_document(archived)

    artifact
    |> Ecto.Changeset.change(
      requirement_id: insert(:requirement).id,
      status: :draft,
      kind: :general,
      locked: nil
    )
    |> Repo.update!()

    assert [] == Documents.list_library_label_candidates()

    for id <- [archived.id, artifact.id, UUIDv7.generate()] do
      args = %{document_id: id, label_id: label_id}

      if id in [archived.id, artifact.id] do
        {_, reader} =
          seed_grant(insert(:multica_agent), ["tool:document-show", resource_grant("document")])

        uri = "rinto://document/#{id}"

        for result <- [
              value(call(base, reader, "document-show", %{document_id: id})),
              resource_value(base, reader, uri, uri)
            ] do
          assert result["labels_status"] == "not_applicable"
          refute Map.has_key?(result, "labels")
        end
      end

      for name <- ~w(document-bind_label document-unbind_label) do
        assert value(call(base, token, name, args)) == %{"code" => "not_found"}
      end
    end

    id = insert(:document_revision).document_id
    missing_label = %{document_id: id, label_id: UUIDv7.generate()}
    invalid_label = %{document_id: id, label_id: "0123456789abcdef"}

    assert value(call(base, token, "document-bind_label", missing_label)) == %{
             "code" => "not_found"
           }

    assert value(call(base, token, "document-bind_label", invalid_label)) == %{
             "code" => "bad_request"
           }
  end

  test "a document label read grant cannot discover or call other label tools", %{base: base} do
    {credential_id, token} = seed_grant(insert(:multica_agent), ["tool:document-list_labels"])
    document_id = insert(:document_revision).document_id
    assert {:ok, %{id: label_id}} = RintoPMO.PropertyFixture.label("area", "Not writable")
    args = %{document_id: document_id, label_id: label_id}

    assert names(mcp(base, token, "tools/list")) == []
    unavailable = rejection(call(base, token, "unregistered_tool"))

    assert rejection(call(base, token, "document-list_label_candidates")) == unavailable

    for name <- ~w(document-bind_label document-unbind_label) do
      assert rejection(call(base, token, name, args)) == unavailable
    end

    assert rejection(call(base, token, "document-list_labels", %{document_id: document_id})) ==
             unavailable

    retired = ~w(document-list_labels document-list_label_candidates)

    {_, old} =
      seed_grant(
        insert(:multica_agent),
        Enum.map(["document-list_labels" | @document_label_tools], &"tool:#{&1}")
      )

    assert names(mcp(base, old, "tools/list")) == @document_label_tools

    for name <- retired do
      refute Enum.any?(Server.definition(All, []).tools, &(&1.name == name))
      assert {:error, :invalid_capability_keys} = Capabilities.validate(["tool:" <> name])
      assert rejection(call(base, old, name, %{})) == unavailable
    end

    assert %{status: 204} = web(base, :delete, @management <> "/" <> credential_id)

    assert %{status: 401} =
             call(base, token, "document-list_labels", %{document_id: document_id})
  end

  test "public link conversion uses only tool:link-convert, rejects retired reference-resolve, and enforces strict schema",
       %{base: base} do
    agent = insert(:multica_agent)
    revision = insert(:document_revision, title: "Reference target")
    requirement = insert(:requirement, title: "Hidden requirement")
    {:ok, book} = RintoPMO.Reviews.create_review(%{title: "Hidden draft book"})
    id = revision.document_id
    origin = "https://pmo.example.test:8443"
    uri = "rinto://document/#{id}"
    args = %{"input" => "#{origin}/documents/#{id}"}
    detail = "tool:document-get_content"

    assert %{status: 200, body: catalog} = web(base, :get, @management <> "/catalog")

    assert Enum.sort(Map.keys(catalog)) ==
             ~w(actors catalog_version cells completion_enabled mapping_version prompts resource_templates resources tools)

    refute Map.has_key?(catalog, "retired")
    assert catalog["mapping_version"] == "r8.7"

    assert %{status: 201, body: %{"credential" => %{"id" => credential_id}, "token" => token}} =
             web(base, :post, @management, %{
               actor_id: agent.id,
               capability_keys: [@convert_grant]
             })

    assert names(mcp(base, token, "tools/list")) == [@convert]

    for {type, target_id, input} <- [
          {"document", id, "#{origin}/documents/#{id}"},
          {"requirement", requirement.id, "rinto://requirement/#{requirement.id}"},
          {"draft_book", book.id, "#{origin}/r/draft_book/#{book.id}"}
        ] do
      expected = %{
        "type" => type,
        "id" => target_id,
        "uri" => "rinto://#{type}/#{target_id}",
        "web_url" => "#{origin}/r/#{type}/#{target_id}"
      }

      assert %{status: 200, body: %{"result" => result}} =
               call(base, token, @convert, %{"input" => input})

      assert [%{"type" => "text", "text" => text}] = result["content"]
      assert JSON.decode!(text) == expected
      assert result["structuredContent"] == expected
      refute result["isError"]
    end

    # Only tool:link-convert grants no resource read or detail tool access.
    assert resource_error(base, token, uri) == {-31_000, "Resource unavailable"}
    unavailable = rejection(call(base, token, "unregistered_tool"))

    assert rejection(call(base, token, "document-get_content", %{"document_id" => id})) ==
             unavailable

    # Strict schema validation rejects missing, non-string, and extra arguments.
    for bad_args <- [%{}, %{"input" => 123}, %{"input" => uri, "extra" => true}] do
      assert {200, -32_602} = rejection(call(base, token, @convert, bad_args))
    end

    # Retired reference-resolve grant, detail tools, and resource templates do not grant link-convert.
    {_, legacy} =
      seed_grant(agent, [
        detail,
        "resource_template:rinto://document/{id}",
        @retired_resolve_grant,
        "tool:reference_resolve",
        "tool:reference_read"
      ])

    assert names(mcp(base, legacy, "tools/list")) == ["document-get_content"]
    assert rejection(call(base, legacy, @convert, args)) == unavailable

    for caller <- [token, legacy],
        old_name <- ~w(reference-resolve reference_resolve reference_read reference-read) do
      assert rejection(call(base, caller, old_name, args)) == unavailable
    end

    assert {:error, :invalid_capability_keys} = Capabilities.validate([@retired_resolve_grant])

    assert %{status: 204} = web(base, :delete, @management <> "/" <> credential_id)
    assert %{status: 401} = mcp(base, token, "tools/list")
    assert %{status: 401} = call(base, token, @convert, args)
  end

  test "link-convert emits zero business repo queries, zero outbound TCP connections, and zero Resolver/ResourceDetails calls across success and all error branches",
       %{base: base} do
    agent = insert(:multica_agent)
    {_, token} = seed_grant(agent, [@convert_grant])
    {_, reader_token} = seed_grant(agent, ["resource_template:rinto://document/{id}"])
    doc = insert(:document_revision, title: "Positive control doc")

    previous_origin = Application.fetch_env(:rinto_pmo, :reference_origin)
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listen_socket)
    test_pid = self()

    start_supervised!(
      {Task,
       fn ->
         case :gen_tcp.accept(listen_socket) do
           {:ok, sock} ->
             send(test_pid, {:sentinel_hit, port})
             :gen_tcp.close(sock)

           {:error, _closed} ->
             :ok
         end
       end}
    )

    {:ok, sentinel_origin} = Web.parse_origin("https://127.0.0.1:#{port}")
    Application.put_env(:rinto_pmo, :reference_origin, sentinel_origin)

    query_handler = "link-convert-zero-repo-#{System.unique_integer([:positive])}"
    queries = start_supervised!({Agent, fn -> [] end}, id: :repo_query_log)
    trace_log = start_supervised!({Agent, fn -> [] end}, id: :trace_call_log)
    collector = spawn_link(fn -> mcp_trace_loop(trace_log) end)

    :ok =
      :telemetry.attach(
        query_handler,
        [:rinto_pmo, :repo, :query],
        fn _event, _measurements, meta, agent_pid ->
          Agent.update(agent_pid, &[meta.query | &1])
        end,
        queries
      )

    on_exit(fn ->
      :telemetry.detach(query_handler)
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Resolver, :_, :_}, false, [:local])
      :erlang.trace_pattern({ResourceDetails, :_, :_}, false, [:local])
      send(collector, :stop)
      :gen_tcp.close(listen_socket)

      case previous_origin do
        {:ok, origin} -> Application.put_env(:rinto_pmo, :reference_origin, origin)
        :error -> Application.delete_env(:rinto_pmo, :reference_origin)
      end
    end)

    :erlang.trace_pattern({Resolver, :_, :_}, true, [:local])
    :erlang.trace_pattern({ResourceDetails, :_, :_}, true, [:local])
    :erlang.trace(:processes, true, [:call, {:tracer, collector}])

    # Positive control: confirm the independent tracer captures both Resolver and ResourceDetails.
    assert {:ok, []} = Resolver.resolve([])

    assert %{"id" => _} =
             resource_value(
               base,
               reader_token,
               "rinto://document/#{doc.document_id}",
               "rinto://document/#{doc.document_id}"
             )

    flush_all_traces(collector)

    positive = Agent.get(trace_log, & &1)

    assert Enum.any?(
             positive,
             &match?({:trace, _, :call, {Resolver, :resolve, _}}, &1)
           )

    assert Enum.any?(
             positive,
             &match?({:trace, _, :call, {ResourceDetails, :read, _}}, &1)
           )

    # Clear both logs and run success + all 3 error branches on link-convert.
    Agent.update(trace_log, fn _ -> [] end)
    Agent.update(queries, fn _ -> [] end)

    target_id = UUIDv7.generate()
    doc_id = UUIDv7.generate()

    for input <- [
          "rinto://document/#{target_id}",
          "https://127.0.0.1:#{port}/r/draft_book/#{target_id}",
          "https://127.0.0.1:#{port}/documents/#{doc_id}?block=#{target_id}"
        ] do
      assert %{status: 200, body: %{"result" => result}} =
               call(base, token, @convert, %{"input" => input})

      refute result["isError"]
    end

    assert tool_error(call(base, token, @convert, %{"input" => "rinto://fact/#{target_id}"})) =~
             "server returned 422 (unsupported_link_type):"

    for invalid <- [
          "https://127.0.0.1:#{port}/unknown",
          "http://127.0.0.1:#{port}/r/document/#{target_id}",
          "HTTPS://127.0.0.1:#{port}/r/document/#{target_id}",
          ""
        ] do
      resp = call(base, token, @convert, %{"input" => invalid})
      assert tool_error(resp) =~ "server returned 422 (invalid_link_address):"
      refute Map.has_key?(resp.body["result"], "structuredContent")
    end

    Application.delete_env(:rinto_pmo, :reference_origin)

    origin_resp =
      call(base, token, @convert, %{"input" => "rinto://document/#{target_id}"})

    assert tool_error(origin_resp) =~
             "server returned 503 (reference_origin_not_configured):"

    refute Map.has_key?(origin_resp.body["result"], "structuredContent")

    flush_all_traces(collector)
    assert Agent.get(queries, & &1) == []
    assert Agent.get(trace_log, & &1) == []
    refute_receive {:sentinel_hit, _}, 50
  end

  test "each draft book grant publishes and authorizes only its own protocol name", %{base: base} do
    agent = insert(:multica_agent)
    {_, token} = seed_grant(agent, Enum.map(@draft_book_grants, &elem(&1, 1)))
    assert names(mcp(base, token, "tools/list")) == Enum.sort(@draft_book_names)
    unavailable = rejection(call(base, token, "unregistered_tool"))

    for {allowed, legacy_grant} <- @draft_book_grants do
      assert %{status: 201, body: %{"token" => single}} =
               web(base, :post, @management, %{
                 actor_id: agent.id,
                 capability_keys: ["tool:#{allowed}"]
               })

      {_, legacy_single} = seed_grant(agent, [legacy_grant])
      assert names(mcp(base, single, "tools/list")) == [allowed]
      assert names(mcp(base, legacy_single, "tools/list")) == [allowed]

      for other <- @draft_book_names -- [allowed] do
        assert rejection(call(base, single, other)) == unavailable
      end
    end

    suffixes = ~w(list create update archive restore show document_create document_update
                  document_list document_show document_revisions document_revision)

    for prefix <- ~w(workset_ review_), suffix <- suffixes do
      assert rejection(call(base, token, prefix <> suffix)) == unavailable
    end

    for suffix <- ~w(show document_list document_show document_revisions document_revision
                      prototype_update prototype_delete prototype_preview) do
      assert rejection(draft_call(base, token, suffix, %{})) == unavailable
    end

    book = draft_book(base, token)
    uri = "rinto://draft_book/#{book}"

    assert %{body: %{"error" => %{"data" => %{"fastestmcp" => %{"code" => "not_found"}}}}} =
             mcp(base, token, "resources/read", %{"uri" => uri})

    {_, legacy} =
      seed_grant(agent, Enum.map(suffixes, &("tool:workset_" <> &1)))

    for name <- ~w(draft_book-prototype_create draft_book-prototype_append_files) do
      assert rejection(call(base, legacy, name, prototype_args(book))) == unavailable
    end

    writes = Repo.aggregate(Review, :count)
    {_, empty} = seed_grant(agent, [])

    assert rejection(draft_call(base, empty, "create", %{title: "Empty grant set"})) ==
             unavailable

    {revoked_id, revoked} = seed_grant(agent, ["tool:workset_create"])
    assert %{status: 204} = web(base, :delete, @management <> "/" <> revoked_id)
    assert %{status: 401} = draft_call(base, revoked, "create", %{title: "Revoked"})
    assert %{status: 401} = draft_call(base, nil, "create", %{title: "Anonymous"})
    assert Repo.aggregate(Review, :count) == writes
  end

  test "legacy writes normalize before validation and store only canonical keys", %{base: base} do
    setting = :mcp_legacy_key_issuance_until
    previous = Application.fetch_env(:rinto_pmo, setting)

    on_exit(fn ->
      case previous do
        {:ok, until} -> Application.put_env(:rinto_pmo, setting, until)
        :error -> Application.delete_env(:rinto_pmo, setting)
      end
    end)

    Application.put_env(:rinto_pmo, setting, DateTime.add(DateTime.utc_now(), 3600))
    agent = insert(:multica_agent)
    old = "tool:workset_list"
    new = "tool:draft_book-list"
    {untouched, original_token} = seed_grant(agent, Enum.map(@draft_book_grants, &elem(&1, 1)))
    original = Repo.get!(Credential, untouched)
    payload = %{actor_id: agent.id, capability_keys: [old]}
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    log =
      capture_log([level: :debug], fn ->
        assert %{
                 status: 201,
                 body: %{
                   "credential" => %{"id" => id, "capability_keys" => [^new]},
                   "token" => token
                 }
               } =
                 web(base, :post, @management, payload)

        assert Repo.get!(Credential, id).capability_keys == [new]

        assert %{
                 status: 200,
                 body: %{"credential" => %{"capability_keys" => ["tool:draft_book-update"]}}
               } =
                 web(base, :patch, @management <> "/" <> id, %{
                   capability_keys: ["tool:workset_update"]
                 })

        assert Repo.get!(Credential, id).capability_keys == ["tool:draft_book-update"]
        assert_invalid_grants(base, :post, @management, %{payload | capability_keys: [old, new]})

        assert_invalid_grants(base, :patch, @management <> "/" <> id, %{
          capability_keys: [old, new]
        })

        count = Repo.aggregate(Credential, :count)
        Application.put_env(:rinto_pmo, setting, DateTime.utc_now())
        assert_invalid_grants(base, :post, @management, payload)
        assert_invalid_grants(base, :patch, @management <> "/" <> id, %{capability_keys: [old]})
        assert Repo.aggregate(Credential, :count) == count
        assert Repo.get!(Credential, id).capability_keys == ["tool:draft_book-update"]
        assert {:ok, %{credential_id: ^untouched}} = MCPCredentials.authenticate(original_token)
        assert names(mcp(base, original_token, "tools/list")) == Enum.sort(@draft_book_names)
        assert %{"draft_books" => _} = value(draft_call(base, original_token, "list", %{}))

        assert %{status: 200, body: %{"tokens" => rows}} = web(base, :get, @management)

        assert Enum.find(rows, &(&1["id"] == untouched))["capability_keys"] |> Enum.sort() ==
                 Enum.map(
                   original.capability_keys,
                   &String.replace_prefix(&1, "tool:workset_", "tool:draft_book-")
                 )
                 |> Enum.sort()

        assert %{status: 200, body: %{"tools" => tools}} =
                 web(base, :get, @management <> "/catalog")

        assert Enum.filter(tools, &(&1["name"] in @draft_book_names)) |> Enum.map(& &1["key"]) ==
                 Enum.map(Enum.sort(@draft_book_names), &"tool:#{&1}")

        assert Repo.get!(Credential, untouched) == original
        send(self(), {:issued_for_log_test, token})
      end)

    assert_received {:issued_for_log_test, token}
    assert length(Regex.scan(~r/legacy_mcp_grant_key/, log)) == 2
    refute log =~ token
    refute log =~ Actors.configured_token()
    for {_, old_key} <- @draft_book_grants, do: refute(log =~ old_key)
  end

  test "6b(a,b): regrant applies only to the frozen domain and preserves later approved access",
       %{base: base} do
    agent = insert(:multica_agent)

    {first, first_token} =
      seed_grant(agent, ~w(tool:workset_list tool:workset_update tool:fact-list))

    {later, later_token} = seed_grant(agent, ~w(tool:workset_list tool:workset_update))
    freeze_cleanup_roster()

    assert %{status: 200} =
             replace_grants(
               base,
               later,
               ~w(tool:draft_book-list tool:draft_book-update tool:draft_book-create)
             )

    set_cleanup_decision(first, ["tool:draft_book-list"], false)
    set_cleanup_decision(later, ["tool:draft_book-list"], false)
    assert %{status: 200} = replace_grants(base, first, ~w(tool:draft_book-list tool:fact-list))

    assert %{status: 200} =
             replace_grants(base, later, ~w(tool:draft_book-list tool:draft_book-create))

    assert Repo.get!(Credential, first).capability_keys == ~w(tool:draft_book-list tool:fact-list)

    assert Repo.get!(Credential, later).capability_keys ==
             ~w(tool:draft_book-create tool:draft_book-list)

    assert names(mcp(base, first_token, "tools/list")) == ~w(draft_book-list fact-list)
    assert names(mcp(base, later_token, "tools/list")) == ~w(draft_book-create draft_book-list)

    for token <- [first_token, later_token] do
      assert rejection(draft_call(base, token, "update", %{})) ==
               rejection(call(base, token, "unregistered_tool"))

      assert %{"draft_books" => _} = value(draft_call(base, token, "list", %{}))
    end

    assert %{"id" => _} =
             value(draft_call(base, later_token, "create", %{title: "Retained create"}))

    assert [[0, true, %{"regranted" => 2}, _rows]] = cleanup_report()
  end

  test "6b(c,d): convergence and deferral do not prove withdrawal", %{base: base} do
    agent = insert(:multica_agent)
    {id, token} = seed_grant(agent, ["tool:workset_list"])
    freeze_cleanup_roster()

    set_cleanup_decision(id, [], true)

    assert [[1, false, %{"deferred" => 1}, [%{"still_old" => ["tool:workset_list"]}]]] =
             cleanup_report()

    assert %{status: 200} = replace_grants(base, id, ~w(tool:draft_book-list tool:fact-list))
    assert Repo.get!(Credential, id).capability_keys == ~w(tool:draft_book-list tool:fact-list)

    assert [[0, false, %{"deferred" => 1}, [%{"still_new" => ["tool:draft_book-list"]}]]] =
             cleanup_report()

    set_cleanup_decision(id, [], false)
    assert [[0, false, %{"pending" => 1}, _]] = cleanup_report()

    stored = Repo.get!(Credential, id)
    assert %{status: 200} = replace_grants(base, id, ["tool:fact-list"])

    assert %Credential{capability_keys: ["tool:fact-list"], digest: digest, revoked_at: nil} =
             Repo.get!(Credential, id)

    assert digest == stored.digest
    assert names(mcp(base, token, "tools/list")) == ["fact-list"]

    assert rejection(draft_call(base, token, "list", %{})) ==
             rejection(call(base, token, "unregistered_tool"))

    assert [[0, true, %{"cleared" => 1}, _]] = cleanup_report()
  end

  test "cleanup leaves blocked and revoked credentials separate and never replays unrelated grants",
       %{base: base} do
    agent = insert(:multica_agent)
    blocked = insert(:multica_agent)
    {id, token} = seed_grant(agent, ~w(tool:workset_list tool:workset_show tool:fact-list))
    {historical, _} = seed_grant(agent, ["tool:workset_list"])
    {revoked, _} = seed_grant(agent, ["tool:workset_list"])
    {blocked_id, _} = seed_grant(blocked, ["tool:workset_list"])
    assert %{status: 204} = web(base, :delete, @management <> "/" <> historical)
    Repo.update!(Ecto.Changeset.change(blocked, enabled: false, archived_at: DateTime.utc_now()))
    freeze_cleanup_roster()

    assert %{rows: rows} =
             Repo.query!("SELECT id::text, status, target_old FROM draft_book_grant_roster")

    for [roster_id, status, old] <- rows do
      cred = Repo.get!(Credential, roster_id) |> Repo.preload(:actor)
      assert status == to_string(MCPCredentials.status(cred))
      assert old == ["tool:workset_list"]
    end

    assert length(rows) == 4
    assert %{status: 404} = replace_grants(base, blocked_id, [])
    assert %{status: 204} = web(base, :delete, @management <> "/" <> revoked)
    original = Repo.get!(Credential, id)

    assert %{status: 409, body: %{"error" => "grant_blocked"}} =
             replace_grants(base, id, ["tool:fact-list"])

    assert Repo.get!(Credential, id) == original
    set_cleanup_decision(id, ["tool:draft_book-list"], false)
    assert %{"draft_books" => _} = value(draft_call(base, token, "list", %{}))

    assert [
             [
               1,
               false,
               %{
                 "actor_unavailable" => 1,
                 "historical_revocation" => 1,
                 "revoked_during_cleanup" => 1,
                 "pending" => 1
               },
               _
             ]
           ] = cleanup_report()
  end

  test "cleanup freezes and reconciles against the same seven pairs despite stale session settings",
       %{base: base} do
    {id, token} = seed_grant(insert(:multica_agent), ["tool:workset_list"])
    Repo.query!("SELECT set_config('rinto_mcp.legacy_prefix', $1, true)", ["tool:workset_"])
    freeze_cleanup_roster()

    # A stale setting on reconnect formerly hid the grant without changing the roster.
    Repo.query!("SELECT set_config('rinto_mcp.legacy_prefix', $1, true)", ["tool:workset"])

    assert %{rows: [[^id, ["tool:workset_list"]]]} =
             Repo.query!("SELECT id::text, target_old FROM draft_book_grant_inventory")

    pairs =
      for %{key: key} <- Capabilities.catalog().tools,
          old = Capabilities.legacy_of(key),
          do: [old, key]

    assert length(pairs) == 7
    assert %{rows: mapped} = Repo.query!("SELECT old_key, new_key FROM draft_book_grant_pairs")
    assert Enum.sort(mapped) == Enum.sort(pairs)

    assert [[1, false, %{"pending" => 1}, [%{"id" => ^id, "still_old" => ["tool:workset_list"]}]]] =
             cleanup_report()

    assert %{"draft_books" => _} = value(draft_call(base, token, "list", %{}))
    assert %{status: 200} = replace_grants(base, id, [])
    assert [[0, true, %{"cleared" => 1}, [%{"id" => ^id}]]] = cleanup_report()
  end

  test "cleanup rejects invalid frozen targets even after the global old-key count reaches zero",
       %{base: base} do
    {id, _token} = seed_grant(insert(:multica_agent), ~w(tool:workset_list tool:workset_update))
    freeze_cleanup_roster()

    assert %{status: 200} =
             replace_grants(base, id, ~w(tool:draft_book-list tool:draft_book-update))

    for malformed <- [
          nil,
          [],
          ["tool:worksetlist"],
          ~w(tool:workset_list tool:workset_show),
          ["tool:workset_list"]
        ] do
      Repo.query!("UPDATE draft_book_grant_roster SET target_old = $1", [malformed])

      assert [[0, false, %{"roster_error" => 1}, [%{"id" => ^id, "target_old" => ^malformed}]]] =
               cleanup_report()
    end
  end

  test "a genuinely empty cleanup roster does not block closure" do
    seed_grant(insert(:multica_agent), ~w(tool:draft_book-list tool:workset_show))
    freeze_cleanup_roster()
    assert [[0, true, %{}, []]] = cleanup_report()
  end

  @cleanup_dir Path.expand("../../../../../deploy/mcp-grant-cleanup", __DIR__)
  @cleanup_session File.read!(Path.join(@cleanup_dir, "session.sql"))
  @cleanup_report File.read!(Path.join(@cleanup_dir, "reconcile.sql"))
  @external_resource Path.join(@cleanup_dir, "session.sql")
  @external_resource Path.join(@cleanup_dir, "reconcile.sql")

  defp freeze_cleanup_roster do
    for sql <- String.split(@cleanup_session, ";", trim: true),
        String.trim(sql) != "",
        do: Repo.query!(sql)

    Repo.query!(
      "INSERT INTO draft_book_grant_roster SELECT * FROM draft_book_grant_inventory WHERE cardinality(target_old) > 0"
    )
  end

  defp cleanup_report, do: Repo.query!(@cleanup_report).rows

  defp set_cleanup_decision(id, approved, deferred) do
    Repo.query!(
      """
      INSERT INTO draft_book_grant_decisions (id, approved_new, deferred)
      VALUES ($1::text::uuid, $2, $3)
      ON CONFLICT (id) DO UPDATE SET approved_new = EXCLUDED.approved_new, deferred = EXCLUDED.deferred
      """,
      [id, approved, deferred]
    )
  end

  defp replace_grants(base, id, keys),
    do: web(base, :patch, @management <> "/" <> id, %{capability_keys: keys})

  defp assert_invalid_grants(base, method, path, payload) do
    assert %{status: 422, body: %{"error" => "invalid_capability_keys"}} =
             web(base, method, path, payload)
  end

  test "draft book document reads require the exact grant and matching parent", %{
    base: base,
    current_actor: human
  } do
    {:ok, book} = Reviews.create_review(%{title: "Draft book"})
    {:ok, other_book} = Reviews.create_review(%{title: "Other draft book"})

    {:ok, document} =
      RintoPMO.LegacyDraftFixture.create(book.id, %{title: "Original", markdown: "# First draft"})

    title = "Current title"
    markdown = "# Current body"
    book_id = book.id
    document_id = document.id

    assert {:ok, %{version: 2}} =
             Reviews.DraftBook.update(
               {:web, human.id, RintoPMO.Actors.actor_token_generation()},
               book_id,
               document_id,
               %{
                 "title" => title,
                 "markdown" => markdown,
                 "base_version" => 1
               }
             )

    agent = insert(:multica_agent)
    {_id, reader} = seed_grant(agent, [@draft_book_show_grant])

    assert %{
             status: 200,
             body: %{
               "result" => %{
                 "tools" => [
                   %{
                     "name" => @draft_book_show,
                     "annotations" => %{"readOnlyHint" => true},
                     "inputSchema" => %{"required" => ["draft_book_id", "document_id"]}
                   }
                 ]
               }
             }
           } = mcp(base, reader, "tools/list")

    args = %{draft_book_id: book_id, document_id: document_id}

    assert %{
             "id" => ^document_id,
             "draft_book_id" => ^book_id,
             "title" => ^title,
             "markdown" => ^markdown,
             "version" => 2
           } = value(call(base, reader, @draft_book_show, args))

    assert {:ok, _} = Reviews.set_archived(book_id, true)
    assert %{"markdown" => ^markdown} = value(call(base, reader, @draft_book_show, args))

    missing = call(base, reader, @draft_book_show, %{args | document_id: UUIDv7.generate()})
    assert tool_error(missing) =~ "404 (not_found)"

    wrong_book = call(base, reader, @draft_book_show, %{args | draft_book_id: other_book.id})
    assert tool_error(wrong_book) == tool_error(missing)
    refute Map.has_key?(wrong_book.body["result"], "structuredContent")

    {_id, other} =
      seed_grant(agent, [
        "tool:workset_document_show",
        "tool:workset_document_update",
        resource_grant("draft_book")
      ])

    unavailable = rejection(call(base, other, "unregistered_tool"))
    refute @draft_book_show in names(mcp(base, other, "tools/list"))
    assert rejection(call(base, other, @draft_book_show, args)) == unavailable
    assert %{status: 401} = call(base, nil, @draft_book_show, args)
  end

  test "draft book list filters archive and completion independently and returns only summaries",
       %{base: base} do
    token = draft_book_token()

    open =
      draft_book(base, token, %{
        title: "Active",
        description: "Needle in description",
        meta: %{old: 1}
      })

    completed = draft_book(base, token, %{title: "Needle complete", status: "completed"})
    archived = draft_book(base, token, %{title: "Needle archived", status: "completed"})
    draft_call(base, token, "archive", %{draft_book_id: archived}) |> value()

    value(
      draft_call(base, token, "document_create", %{draft_book_id: open, title: "Hidden directory"})
    )

    assert value(draft_call(base, token, "list", %{q: "needle"})) ==
             %{
               "draft_books" => [
                 %{
                   "id" => open,
                   "title" => "Active",
                   "description" => "Needle in description",
                   "archived_at" => nil,
                   "meta" => %{"old" => 1},
                   "status" => "open"
                 }
               ]
             }

    assert %{"draft_books" => []} = value(draft_call(base, token, "list", %{archived: true}))

    assert %{
             "draft_books" => [
               %{"id" => ^archived, "status" => "completed", "archived_at" => time}
             ]
           } =
             value(draft_call(base, token, "list", %{archived: true, status: "all"}))

    assert is_binary(time)

    assert %{"draft_books" => [%{"id" => ^completed}]} =
             value(draft_call(base, token, "list", %{status: "completed", q: "Needle"}))

    assert %{"draft_books" => books} = value(draft_call(base, token, "list", %{status: "all"}))
    assert MapSet.new(books, & &1["id"]) == MapSet.new([open, completed])

    assert %{"meta" => %{"old" => 1}, "title" => "Renamed"} =
             value(draft_call(base, token, "update", %{draft_book_id: open, title: "Renamed"}))

    assert %{"meta" => %{"new" => 2}} =
             value(draft_call(base, token, "update", %{draft_book_id: open, meta: %{new: 2}}))

    assert %{"meta" => nil} =
             value(draft_call(base, token, "update", %{draft_book_id: open, meta: nil}))
  end

  test "document writes return version only, reject stale writes and cannot cross books", %{
    base: base
  } do
    token = draft_book_token()
    book = draft_book(base, token)
    other = draft_book(base, token)
    create = %{draft_book_id: book, title: "First", markdown: "Initial **draft**"}
    payload = value(draft_call(base, token, "document_create", create))
    assert %{"id" => doc, "version" => 1} = payload
    assert map_size(payload) == 2

    args = %{draft_book_id: book, document_id: doc, base_version: 1, markdown: "New body"}

    assert %{"id" => doc, "version" => 2} ==
             value(draft_call(base, token, "document_update", args))

    for {edit, error} <- [
          {%{args | markdown: "Stale overwrite"}, "stale_review_document"},
          {%{args | draft_book_id: other, base_version: 2}, "not_found"}
        ] do
      assert tool_error(draft_call(base, token, "document_update", edit)) =~ error
    end

    assert {:ok, %{title: "First", markdown: "New body", version: 2}} =
             Reviews.current_revision(book, doc)

    assert [%{version: 2}, %{version: 1, id: initial}] = Reviews.list_revisions(book, doc)
    stored = Reviews.get_document!(book, doc)
    assert stored.title == nil and stored.markdown == nil

    assert {:ok, %{markdown: original}} =
             Reviews.Content.resolve(Repo, stored, {:revision, initial})

    assert original == create.markdown
    assert %Document{is_native: false} = Repo.get!(Document, stored.document_id)
    refute Repo.exists?(from(d in Document, where: d.is_native))

    assert %{"id" => doc, "version" => 3} ==
             value(
               draft_call(base, token, "document_update", %{args | base_version: 2, markdown: ""})
             )

    assert {:ok, %{markdown: "", title: "First"}} = Reviews.current_revision(book, doc)
  end

  test "completed books remain editable; archive protects both kinds of content until restore",
       %{base: base} do
    token = draft_book_token()
    book = draft_book(base, token, %{status: "completed"})
    draft = %{draft_book_id: book, title: "Writable"}

    assert %{"id" => doc, "version" => 1} =
             value(draft_call(base, token, "document_create", draft))

    files = prototype_args(book)

    assert %{"prototype_id" => prototype} =
             value(draft_call(base, token, "prototype_create", files))

    edit = %{draft_book_id: book, document_id: doc, base_version: 1, title: "Edited"}
    append = append_args(book, prototype, [file("index.html", "<p>Ready</p>")])

    assert %{"id" => ^book, "archived_at" => timestamp} =
             value(draft_call(base, token, "archive", %{draft_book_id: book}))

    assert is_binary(timestamp)

    for {action, args} <- [
          {"update", %{draft_book_id: book, status: "open"}},
          {"document_create", draft},
          {"document_update", edit},
          {"prototype_create", files},
          {"prototype_append_files", append}
        ] do
      assert tool_error(draft_call(base, token, action, args)) =~ "review_archived"
    end

    assert %{status: :completed} = Reviews.get_review!(book)
    assert [%{id: ^doc, title: "Writable", version: 1}] = Reviews.list_documents(book)
    assert [%{version: 1}] = Reviews.list_revisions(book, doc)
    assert [%{id: ^prototype, file_count: 1, ready: false}] = WorksetPrototypes.list(book)
    assert {:ok, "body{}"} = WorksetPrototypes.fetch_asset(prototype, "style.css")

    assert %{"id" => ^book, "archived_at" => nil} =
             value(draft_call(base, token, "restore", %{draft_book_id: book}))

    assert %{status: :completed} = Reviews.get_review!(book)
    assert %{"version" => 2} = value(draft_call(base, token, "document_update", edit))
    assert %{"ready" => true} = value(draft_call(base, token, "prototype_append_files", append))
  end

  test "prototype creation and append preserve bytes and reject invalid batches as a whole",
       %{base: base} do
    token = draft_book_token()
    book = draft_book(base, token)
    other = draft_book(base, token)

    assert %{"prototype_id" => prototype} =
             pending =
             value(draft_call(base, token, "prototype_create", prototype_args(book)))

    assert pending == %{
             "prototype_id" => prototype,
             "ready" => false,
             "file_count" => 1,
             "entry_path" => "index.html"
           }

    entry = ~s(<link rel="stylesheet" href="style.css"><p>Draft prototype</p>)
    append = append_args(book, prototype, [file("index.html", entry)])

    assert tool_error(
             draft_call(base, token, "prototype_append_files", %{append | draft_book_id: other})
           ) =~ "not_found"

    assert value(draft_call(base, token, "prototype_append_files", append)) ==
             %{pending | "ready" => true, "file_count" => 2}

    asset = <<0, 128, 255>>

    assert %{"file_count" => 3} =
             value(
               draft_call(
                 base,
                 token,
                 "prototype_append_files",
                 append_args(book, prototype, [file("assets/pixel.bin", asset)])
               )
             )

    assert WorksetPrototypes.fetch_asset(prototype, "assets/pixel.bin") == {:ok, asset}

    for {files, error} <- [
          {[file("index.html", "replace")], "prototype_path_conflict"},
          {[file("style.css/theme.css", "file/dir")], "prototype_path_conflict"},
          {[file("a.css", "first"), file("a.css", "second")], "invalid_prototype_bundle"},
          {[file("../outside.css", "")], "invalid_prototype_bundle"},
          {[%{path: "bad.css", content_base64: "!invalid!"}], "invalid_prototype_bundle"},
          {[file("big.css", :binary.copy("x", 2 * 1024 * 1024 + 1))], "prototype_too_large"}
        ] do
      args = append_args(book, prototype, [file("logo.png", <<1, 2>>) | files])
      assert tool_error(draft_call(base, token, "prototype_append_files", args)) =~ error
      assert WorksetPrototypes.fetch_asset(prototype, "logo.png") == {:error, :not_found}
      assert WorksetPrototypes.fetch_asset(prototype, "index.html") == {:ok, entry}

      assert %{ready: true, entry_path: "index.html", file_count: 3} =
               WorksetPrototypes.get!(book, prototype)
    end
  end

  defp draft_book_token do
    {_, token} = seed_grant(insert(:multica_agent), Enum.map(@draft_book_grants, &elem(&1, 1)))
    token
  end

  defp draft_book(base, token, attrs \\ %{}) do
    %{"id" => book} =
      value(draft_call(base, token, "create", Map.put_new(attrs, :title, "Draft book")))

    book
  end

  defp draft_call(base, token, suffix, args), do: call(base, token, "draft_book-" <> suffix, args)

  defp prototype_args(book),
    do: %{
      draft_book_id: book,
      title: "UI prototype",
      entry_path: "index.html",
      files: [file("style.css", "body{}")]
    }

  defp append_args(book, prototype, files),
    do: %{draft_book_id: book, prototype_id: prototype, files: files}

  defp file(path, bytes), do: %{path: path, content_base64: Base.encode64(bytes)}

  test "nine resource templates are independent, do not enumerate records, and recheck grants in session",
       %{base: base, current_actor: human} do
    agent = insert(:multica_agent)
    details = resource_fixtures(human)
    {_, empty} = seed_grant(agent, [])
    {_, combined} = seed_grant(agent, Enum.map(@resource_types, &resource_grant/1))
    assert discovered_templates(base, combined) == Enum.map(@resource_types, &resource_template/1)

    for {type, id, pages, expected} <- details do
      canonical = "rinto://#{type}/#{id}"
      uris = [canonical | Enum.map(pages, &(@release_origin <> &1))]
      key = resource_grant(type)

      assert %{
               status: 201,
               body: %{"token" => token, "credential" => %{"id" => credential}}
             } = web(base, :post, @management, %{actor_id: agent.id, capability_keys: [key]})

      assert discovered_templates(base, token) == [resource_template(type)]
      assert names(mcp(base, token, "tools/list")) == []

      assert %{status: 200, body: %{"result" => %{"resources" => []}}} =
               mcp(base, token, "resources/list")

      opts = resource_session(base, token)

      assert %{status: 200, body: %{"result" => %{"capabilities" => %{"resources" => _}}}} =
               mcp(base, token, "server/discover")

      assert {_, -32_601} =
               rejection(mcp(base, token, "resources/subscribe", %{"uri" => canonical}, opts))

      values = Enum.map(uris, &resource_value(base, token, &1, canonical, opts))

      # The time-dependent summary's as_of can advance while serving separate requests.
      compare = fn value ->
        if type == "requirement",
          do: update_in(value["tracking"], &Map.delete(&1, "as_of")),
          else: value
      end

      assert Enum.uniq(Enum.map(values, compare)) == [compare.(expected)]

      for uri <- uris do
        assert resource_error(base, empty, uri) == {-31_000, "Resource unavailable"}
      end

      for {other_type, other_id, other_pages, _} <- details, other_type != type do
        for uri <- [
              "rinto://#{other_type}/#{other_id}"
              | Enum.map(other_pages, &(@release_origin <> &1))
            ] do
          assert resource_error(base, token, uri) == {-31_000, "Resource unavailable"}
        end
      end

      assert %{status: 200} =
               web(base, :patch, @management <> "/" <> credential, %{capability_keys: []})

      assert discovered_templates(base, token) == []

      for uri <- uris do
        assert resource_error(base, token, uri, opts) == {-32_002, "Resource unavailable"}
      end

      assert :ok = MCPCredentials.revoke(human, credential)
      for uri <- uris, do: assert(%{status: 401} = resource_read(base, token, uri, opts))
    end
  end

  test "requirement templates read requirement details without leaking descendants or state logs",
       %{base: base} do
    {_, token} = seed_grant(insert(:multica_agent), [resource_grant("requirement")])
    parent = insert(:requirement, title: "Parent")
    insert(:requirement, parent: parent)
    archived = insert(:requirement)
    assert {:ok, %{id: label}} = RintoPMO.PropertyFixture.label("scope", "own")
    assert {:ok, _} = Requirements.bind_label(archived.id, label)
    closed = archived |> Ecto.Changeset.change(status: :cancelled) |> Repo.update!()
    archived = closed |> Ecto.Changeset.change(archived_at: DateTime.utc_now()) |> Repo.update!()
    parent_uri = "rinto://requirement/#{parent.id}"
    archived_uri = "rinto://requirement/#{archived.id}"

    parent_view = resource_value(base, token, parent_uri, parent_uri)

    assert %{"tracking" => %{"kind" => "aggregate", "total_leaves" => 1}, "multica_issues" => []} =
             parent_view

    refute Map.has_key?(parent_view, "children")
    refute Map.has_key?(parent_view, "status_log")

    assert [] == parent_view["labels"]

    assert %{"archived_at" => time, "labels" => [%{"id" => ^label}]} =
             resource_value(base, token, archived_uri, archived_uri)

    assert {:ok, _, 0} = DateTime.from_iso8601(time)

    Repo.delete!(archived)

    for input <- [archived_uri, @release_origin <> "/requirements/#{archived.id}"] do
      assert resource_error(base, token, input) == {-31_000, "Resource unavailable"}
    end
  end

  test "Fact, Habit and Skill resources match current and revision tools, including pending-only visibility",
       %{base: base, current_actor: human} do
    agent = insert(:multica_agent)
    audit = %{actor_id: agent.id, channel: "mcp"}
    {_old, tools} = seed_grant(agent, @knowledge_show_grants)
    {credential, token} = seed_grant(agent, Enum.map(~w(fact habit skill), &resource_grant/1))
    opts = resource_session(base, token)

    {fact, old_fact} = skill_source(Facts, audit, "Original Fact")
    {habit, old_habit} = skill_source(Habits, audit, "Original Habit")
    fact_head = confirm_resource_revision(Facts, audit, fact, old_fact, "Current Fact")
    habit_head = confirm_resource_revision(Habits, audit, habit, old_habit, "Current Habit")

    pending_habit = pending_resource_revision(Habits, audit, habit, habit_head, "Pending Habit")

    skill = %{
      name: "Skill",
      summary: "Summary",
      body: "Earlier",
      sources: [%{source_id: fact, source_revision_id: old_fact}]
    }

    skill_author = issue_tool(base, agent, "skill-create")
    first = value(call(base, skill_author, "skill-create", skill))
    skill_id = first["id"]
    old_skill = first["revision_id"]

    second =
      value(
        call(
          base,
          skill_author,
          "skill-create",
          %{skill | body: "Later", sources: [%{source_id: habit, source_revision_id: habit_head}]}
          |> Map.merge(%{skill_id: skill_id, base_revision_id: old_skill})
        )
      )

    skill_head = second["revision_id"]

    for {type, id} <- [{"fact", fact}, {"habit", habit}, {"skill", skill_id}] do
      {_, single} = seed_grant(agent, [resource_grant(type)])
      assert discovered_templates(base, single) == [resource_template(type)]

      for {other, other_id} <- [{"fact", fact}, {"habit", habit}, {"skill", skill_id}],
          other != type,
          {history?, full?} <- knowledge_views(other),
          uri <- knowledge_uris(other, other_id, history?, full?) do
        assert resource_error(base, single, uri) == {-31_000, "Resource unavailable"}
      end

      [canonical | _] = inputs = knowledge_uris(type, id, true)

      for uri <- inputs,
          do: assert(%{"revisions" => [_ | _]} = resource_value(base, single, uri, canonical))
    end

    for {type, id, ordered_revisions} <- [
          {"fact", fact, [fact_head, old_fact]},
          {"habit", habit, [pending_habit, habit_head, old_habit]},
          {"skill", skill_id, [skill_head, old_skill]}
        ],
        history? <- [false, true] do
      arguments = if history?, do: %{id: id, include_revisions: true}, else: %{id: id}
      expected = value(call(base, tools, type <> "-show", arguments))
      [canonical | _] = inputs = knowledge_uris(type, id, history?)

      if history? do
        assert Enum.map(expected["revisions"], & &1["revision_id"]) == ordered_revisions
      else
        refute Map.has_key?(expected, "revisions")
      end

      for uri <- inputs do
        assert resource_value(base, token, uri, canonical, opts) == expected
        assert resource_error(base, tools, uri) == {-31_000, "Resource unavailable"}
      end
    end

    for {type, context, field} <- [{"fact", Facts, "fact_id"}, {"habit", Habits, "habit_id"}] do
      assert {:ok, %{^field => id, "pending_revision_id" => pending}} =
               LegacyKnowledgeFixture.register(
                 context,
                 %{
                   subject: "Pending only",
                   statement: "Not current",
                   request_id: UUIDv7.generate()
                 },
                 audit
               )

      for full? <- [false, true] do
        args = if full?, do: %{id: id, view: "full"}, else: %{id: id}
        assert tool_error(call(base, tools, type <> "-show", args)) =~ "not_found"

        for uri <- knowledge_uris(type, id, false, full?) do
          assert resource_error(base, token, uri, opts) == {-32_002, "Resource unavailable"}
        end

        expected =
          value(call(base, tools, type <> "-show", Map.put(args, :include_revisions, true)))

        body_key = if full?, do: "markdown", else: "summary"

        assert %{
                 "revisions" => [
                   %{
                     "revision_id" => ^pending,
                     ^body_key => "Not current",
                     "status" => "pending",
                     "classification" => "current_pending"
                   }
                 ]
               } = expected

        refute Map.has_key?(expected, "revision_id")
        refute Map.has_key?(expected, "statement")
        refute Map.has_key?(expected, "current_revision_id")
        refute Map.has_key?(expected, "pending_revision_id")

        history = %{id: id, page: "history", include_revisions: true}

        assert %{
                 "current_revision_id" => nil,
                 "pending_revision_id" => ^pending,
                 "revisions" => [%{"revision_id" => ^pending}]
               } =
                 directory =
                 value(call(base, tools, type <> "-show", history))

        refute Map.has_key?(hd(directory["revisions"]), "statement")

        [canonical | _] = inputs = knowledge_uris(type, id, true, full?)

        for uri <- inputs,
            do: assert(resource_value(base, token, uri, canonical, opts) == expected)
      end
    end

    assert %{status: 200} =
             web(base, :patch, @management <> "/" <> credential, %{capability_keys: []})

    for {type, id} <- [{"fact", fact}, {"habit", habit}, {"skill", skill_id}],
        {history?, full?} <- knowledge_views(type),
        uri <- knowledge_uris(type, id, history?, full?) do
      assert resource_error(base, token, uri, opts) == {-32_002, "Resource unavailable"}
    end

    assert :ok = MCPCredentials.revoke(human, credential)

    for {type, id} <- [{"fact", fact}, {"habit", habit}, {"skill", skill_id}],
        {history?, full?} <- knowledge_views(type),
        uri <- knowledge_uris(type, id, history?, full?) do
      assert %{status: 401} = resource_read(base, token, uri, opts)
    end
  end

  for {type, domain} <- [{"fact", Facts}, {"habit", Habits}] do
    test "#{type} resource matches all four show views with one template grant",
         %{base: base, current_actor: human} do
      type = unquote(type)
      domain = unquote(domain)
      agent = insert(:multica_agent)
      author = agent.id
      reviewer = human.id
      audit = %{actor_id: author, channel: "mcp"}
      review = %{actor_id: reviewer, channel: "web"}
      key = type <> "_id"

      assert {:ok, %{^key => id, "pending_revision_id" => original}} =
               LegacyKnowledgeFixture.register(
                 domain,
                 %{
                   subject: "Fixture",
                   statement: "Original",
                   evidence: "Original evidence",
                   request_id: "show-full"
                 },
                 audit
               )

      assert {:ok, _} =
               domain.confirm(
                 %{id: id, revision_id: original, expected_current_revision_id: nil},
                 review
               )

      assert {:ok, %{"revision_id" => current}} =
               LegacyKnowledgeFixture.propose(
                 domain,
                 %{
                   id: id,
                   base_revision_id: original,
                   statement: "Current",
                   evidence: "Current evidence",
                   request_id: "show-full-current"
                 },
                 audit
               )

      assert {:ok, _} =
               domain.confirm(
                 %{id: id, revision_id: current, expected_current_revision_id: original},
                 review
               )

      pending = pending_resource_revision(domain, audit, id, current, "Pending")
      {:ok, label} = RintoPMO.PropertyFixture.label("topic", "test full projection")
      assert {:ok, _} = domain.bind_label(id, {:id, label.id}, audit)
      label_id = label.id

      {_id, tool_token} = seed_grant(agent, ["tool:#{type}-show"])
      {_id, resource_token} = seed_grant(agent, [resource_grant(type)])

      assert discovered_templates(base, resource_token) == [resource_template(type)]

      for {history?, full?} <- knowledge_views(type) do
        args = %{id: id, include_revisions: history?}
        args = if full?, do: Map.put(args, :view, "full"), else: args
        expected = value(call(base, tool_token, "#{type}-show", args))
        [canonical | _] = inputs = knowledge_uris(type, id, history?, full?)

        for uri <- inputs do
          assert resource_value(base, resource_token, uri, canonical) == expected
          assert resource_error(base, tool_token, uri) == {-31_000, "Resource unavailable"}
        end

        assert %{"revision_id" => ^current, "content_source" => "dedicated"} = expected
        if type == "habit", do: assert(expected["content_seq"] == 2)

        if full? do
          assert %{
                   "markdown" => "Current\n\nCurrent evidence",
                   "labels" => [%{"id" => ^label_id}],
                   "actor_id" => ^author,
                   "registered_at" => registered_at,
                   "registered_via" => %{"actor_id" => ^author, "channel" => "mcp"},
                   "base_revision_id" => ^original,
                   "proposed_at" => proposed_at,
                   "proposed_via" => %{"actor_id" => ^author, "channel" => "mcp"},
                   "reviewed_at" => reviewed_at,
                   "reviewed_by" => ^reviewer
                 } = expected

          for time <- [registered_at, proposed_at, reviewed_at],
              do: assert({:ok, _, 0} = DateTime.from_iso8601(time))
        else
          assert %{"summary" => "Current\nCurrent evidence", "labels" => [%{"id" => ^label_id}]} =
                   expected

          for field <- ~w(evidence registered_at registered_via proposed_at reviewed_by),
              do: refute(Map.has_key?(expected, field))
        end

        if history? do
          revisions = expected["revisions"]

          assert Enum.map(revisions, &{&1["revision_id"], &1["status"], &1["classification"]}) ==
                   [
                     {pending, "pending", "current_pending"},
                     {current, "confirmed", "current_confirmed"},
                     {original, "confirmed", "historical_confirmed"}
                   ]

          if full? do
            assert [pending_view, current_view, original_view] = revisions
            assert pending_view["reviewed_by"] == nil
            assert current_view["markdown"] == "Current\n\nCurrent evidence"
            assert original_view["markdown"] == "Original\n\nOriginal evidence"
            assert original_view["reviewed_by"] == reviewer
          end
        else
          refute Map.has_key?(expected, "revisions")
        end
      end

      [canonical, page] = knowledge_uris(type, id, true, true)

      reversed_page =
        if type == "fact",
          do: @release_origin <> "/facts?include_revisions=true&fact=#{id}&view=full",
          else: @release_origin <> "/habits/#{id}?include_revisions=true&view=full"

      assert resource_value(base, resource_token, reversed_page, canonical) ==
               resource_value(base, resource_token, page, canonical)

      for uri <- [
            "rinto://#{type}/#{id}?view=full&view=full",
            "rinto://#{type}/#{id}?view=full&include_revisions=false",
            "rinto://#{type}/#{id}?view=essential",
            uri_selection(List.last(knowledge_uris(type, id, false)), "view=full&unknown=true")
          ] do
        assert resource_error(base, resource_token, uri) == {-32_602, "Invalid PMO resource URI"}
      end

      assert rejection(call(base, resource_token, "#{type}-show", %{id: id, view: "full"})) ==
               rejection(call(base, resource_token, "unregistered_tool"))
    end
  end

  test "hidden templates and post-cutover tool names are unavailable even with stored grants",
       %{base: base, current_actor: human} do
    agent = insert(:multica_agent)
    grants = Enum.map(@resource_types, &resource_grant/1)
    {_, token} = seed_grant(agent, grants ++ @knowledge_show_grants ++ ["tool:document-show"])
    hidden = release_fixture([resource_grant("document") | @knowledge_show_grants])
    assert names(mcp(hidden, token, "tools/list")) == ["document-show"]

    assert discovered_templates(hidden, token) ==
             Enum.map(@resource_types -- ["document"], &resource_template/1)

    unavailable = rejection(call(hidden, token, "unregistered_tool"))
    audit = %{actor_id: agent.id, channel: "mcp"}
    {fact, _} = skill_source(Facts, audit, "Migrated Fact")
    {habit, _} = skill_source(Habits, audit, "Migrated Habit")
    author = issue_tool(base, agent, "skill-create")

    %{"id" => skill} =
      value(
        call(base, author, "skill-create", %{
          name: "Skill",
          summary: "Summary",
          body: "Migrated Skill"
        })
      )

    revision = insert(:document_revision)
    id = revision.document_id
    stub_with(RintoPMO.DocumentsMock, Documents)

    for {type, entity} <- [{"fact", fact}, {"habit", habit}, {"skill", skill}] do
      assert rejection(call(hidden, token, type <> "-show", %{id: entity})) == unavailable

      for history? <- [false, true] do
        [canonical | _] = inputs = knowledge_uris(type, entity, history?)

        expected =
          value(call(base, token, type <> "-show", %{id: entity, include_revisions: history?}))

        for uri <- inputs, do: assert(resource_value(hidden, token, uri, canonical) == expected)
      end
    end

    before = value(call(base, token, "document-show", %{document_id: id}))
    assert %{"current_revision_id" => _, "revisions" => [_], "working_copies" => []} = before
    assert value(call(hidden, token, "document-show", %{document_id: id})) == before

    for uri <- ["rinto://document/#{id}", @release_origin <> "/documents/#{id}"] do
      assert resource_error(hidden, token, uri) == {-31_000, "Resource unavailable"}
    end

    # Removal of a template is independent of removal of its legacy tool.
    stop_supervised!({FixtureEndpoint, server: ResourceReleaseFixtureServer})
    stop_supervised!(ResourceReleaseFixtureServer)
    hidden = release_fixture(grants)
    assert discovered_templates(hidden, token) == []

    assert names(mcp(hidden, token, "tools/list")) ==
             ~w(document-show fact-show habit-show skill-show)

    for {type, entity, pages, _} <- resource_fixtures(human),
        uri <- ["rinto://#{type}/#{entity}" | Enum.map(pages, &(@release_origin <> &1))] do
      assert resource_error(hidden, token, uri) == {-31_000, "Resource unavailable"}
    end

    for {type, entity} <- [{"fact", fact}, {"habit", habit}, {"skill", skill}],
        {history?, full?} <- knowledge_views(type),
        uri <- knowledge_uris(type, entity, history?, full?) do
      assert resource_error(hidden, token, uri) == {-31_000, "Resource unavailable"}
    end
  end

  test "resource addresses reject foreign origins, unsupported selectors, wrong owners and stale IDs",
       %{base: base, current_actor: human} do
    {_, token} = seed_grant(insert(:multica_agent), Enum.map(@resource_types, &resource_grant/1))
    details = resource_fixtures(human)
    {"document", document, _, _} = List.keyfind(details, "document", 0)
    {"block", block, _, _} = List.keyfind(details, "block", 0)
    {"annotation", note, _, _} = List.keyfind(details, "annotation", 0)
    {"proposal", proposal, _, _} = List.keyfind(details, "proposal", 0)
    other = insert(:document).id
    old = Repo.get_by!(DocumentRevision, document_id: document, is_latest: false)
    removed = insert(:document_block, revision: old)

    for path <- [
          "/documents/#{other}?block=#{block}",
          "/documents/#{other}?annotation=#{note}",
          "/documents/#{other}/proposals/#{proposal}",
          "/documents/#{document}/proposals/#{other}"
        ] do
      assert resource_error(base, token, @release_origin <> path) ==
               {-31_000, "Resource unavailable"}
    end

    for uri <- [
          "rinto://block/#{removed.block_id}",
          "rinto://requirement/#{other}",
          "rinto://task/#{other}"
        ] do
      assert resource_error(base, token, uri) == {-31_000, "Resource unavailable"}
    end

    for uri <- [
          "rinto://document/#{document}?view=full",
          "rinto://skill/#{other}?view=full",
          "rinto://fact/#{other}?include_revisions=false",
          "rinto://habit/#{other}?include_revisions=true&include_revisions=true",
          "rinto://skill/#{other}?source=#{other}",
          "rinto://document/#{document}?include_revisions=true",
          "rinto://fact/not-a-uuid",
          "https://example.test/requirements/#{other}",
          "https://pmo.example.test/requirements/#{other}",
          "https://user@pmo.example.test:8443/requirements/#{other}",
          @release_origin <> "/documents/#{document}#title",
          @release_origin <> "/documents/#{document}?block=#{block}&annotation=#{note}",
          @release_origin <> "/facts",
          @release_origin <> "/facts?fact=#{other}&candidate=#{other}",
          @release_origin <> "/facts?fact=#{other}&fact=#{other}&view=full",
          @release_origin <> "/facts?fact=#{other}&view=full&view=full",
          @release_origin <> "/habits/#{other}?revision=#{other}",
          @release_origin <> "/skills/#{other}?view=full&include_revisions=true",
          @release_origin <> "/skills/#{other}?source=#{other}",
          @release_origin <> "/r/fact/#{other}"
        ] do
      assert {-32_602, _} = resource_error(base, token, uri)
    end

    assert {_, -32_602} = rejection(mcp(base, token, "resources/read"))
  end

  test "listing, reading and pinning a live proposal require three independent grants", %{
    base: base
  } do
    stub_with(RintoPMO.DocumentsMock, Documents)
    agent = insert(:multica_agent)
    requirement = insert(:requirement)

    revision =
      insert(:document_revision,
        document:
          build(:document,
            requirement_id: requirement.id,
            status: :draft,
            kind: :general,
            locked: nil
          )
      )

    insert(:document_block, revision: revision, role: :title, position: 0, content: "Published")
    doc = revision.document_id
    assert {:ok, _} = Documents.formalize_document(revision.document)
    {_, writer} = seed_grant(agent, ["tool:document-update_content"])

    assert %{"outcome" => "working_copy_saved"} =
             value(
               call(base, writer, "document-update_content", %{
                 document_id: doc,
                 base_revision_id: revision.id,
                 title: "Proposed",
                 working_copy_id: nil,
                 working_copy_version: 0,
                 scope: "requirement",
                 scope_binding_id: revision.document.scope_binding_id,
                 expected_requirement_id: requirement.id
               })
             )

    list = "document-list_proposals"
    get = "document-get_proposal"
    pin = "document-pin_proposal"
    {_, lister} = seed_grant(agent, ["tool:" <> list])
    {_, reader} = seed_grant(agent, ["tool:" <> get])
    {_, pinner} = seed_grant(agent, ["tool:" <> pin])

    for {name, token} <- [{list, lister}, {get, reader}, {pin, pinner}] do
      assert names(mcp(base, token, "tools/list")) == [name]
    end

    scope = %{document_id: doc}

    assert %{"proposals" => [%{"id" => id, "conflicting_proposal_ids" => []} = listed]} =
             value(call(base, lister, list, scope))

    args = Map.put(scope, :proposal_id, id)
    detail = value(call(base, reader, get, args))
    assert Map.delete(listed, "conflicting_proposal_ids") == detail

    assert %{
             "operation" => "title",
             "before" => "Published",
             "after" => "Proposed",
             "actor_id" => author,
             "captured_at" => nil
           } = detail

    assert author == agent.id

    unavailable = rejection(call(base, writer, "unregistered_tool"))

    for {name, input, denied} <- [
          {list, scope, [reader, pinner]},
          {get, args, [lister, pinner]},
          {pin, args, [lister, reader]}
        ],
        token <- denied do
      assert rejection(call(base, token, name, input)) == unavailable
    end

    refute Repo.get(ChangeSnapshot, id)

    assert tool_error(call(base, pinner, pin, args)) =~ "422 (intent_required)"

    pin_args =
      Map.merge(args, %{
        scope: "requirement",
        scope_binding_id: revision.document.scope_binding_id,
        expected_requirement_id: requirement.id,
        base_revision_id: revision.id
      })

    assert %{"id" => ^id, "uri" => uri, "captured_at" => time} =
             value(call(base, pinner, pin, pin_args))

    assert uri == "rinto://proposal/#{id}"
    assert {:ok, _, 0} = DateTime.from_iso8601(time)

    assert %ChangeSnapshot{document_id: ^doc, actor_id: ^author, published_revision_id: nil} =
             Repo.get!(ChangeSnapshot, id)

    assert value(call(base, reader, get, args)) == %{detail | "captured_at" => time}
  end

  test "reading a provisional proposal never pins it and never substitutes after expiry",
       %{base: base, current_actor: human} do
    {_, token} = seed_grant(insert(:multica_agent), [resource_grant("proposal")])
    revision = insert(:document_revision)
    doc = revision.document_id
    changes = [{human.id, %{"before" => "Original", "after" => "Change"}}]
    assert [{snapshot, false}] = ChangeCache.assign(doc, revision.id, changes)
    canonical = "rinto://proposal/#{snapshot.id}"
    inputs = [canonical, @release_origin <> "/documents/#{doc}/proposals/#{snapshot.id}"]

    for uri <- inputs do
      assert %{"after" => "Change", "captured_at" => nil} =
               resource_value(base, token, uri, canonical)
    end

    refute Repo.get(ChangeSnapshot, snapshot.id)
    for _ <- 1..65, do: ChangeCache.assign(UUIDv7.generate(), revision.id, [])
    assert [{replacement, false}] = ChangeCache.assign(doc, revision.id, changes)
    assert replacement.id != snapshot.id

    for uri <- inputs,
        do: assert(resource_error(base, token, uri) == {-31_000, "Resource unavailable"})
  end

  test "only approved component identities are published", %{base: base} do
    assert %{
             tools: tools,
             prompts: prompts,
             resources: [],
             resource_templates: templates,
             providers: []
           } = All.server([])

    assert Enum.sort(Enum.map(templates, & &1.uri_template)) ==
             Enum.map(@resource_types, &"rinto://#{&1}/{id}")

    assert [%{name: @estimate_prompt, version: "1"}, %{name: "skill-prepare"}] =
             Enum.sort_by(prompts, & &1.name)

    assert Enum.sort(Enum.map(tools, & &1.name)) == @all_published_names

    agent = insert(:multica_agent)

    baseline_grants =
      Enum.map(@published_names -- [@download, @prepare], &"tool:#{&1}") ++
        [@prepare_grant, @download_grant, @prompt_grant, "prompt:prepare_skill"]

    {_, baseline} = seed_grant(agent, baseline_grants)

    additional =
      Enum.map(@draft_book_grants ++ @requirement_grants, &elem(&1, 1)) ++
        Enum.map(
          @draft_book_version_names ++ @requirement_body_names ++ @case_names,
          &"tool:#{&1}"
        )

    {_, full} = seed_grant(agent, baseline_grants ++ additional)

    assert names(mcp(base, baseline, "tools/list")) == @published_names
    assert names(mcp(base, full, "tools/list")) == @all_published_names

    grants =
      ~w(tool:label_list tool:label_create tool:label_cleanup tool:guide tool:workset_show
         tool:task_list tool:reference_read tool:requirement_show tool:requirement_tracking
         tool:requirement_status_log tool:schedule tool:history tool:calibration
         prompt:review_habit_candidates) ++
        Enum.map(@legacy_fact_names, &"tool:#{&1}")

    {id, token} = seed_grant(agent, grants)
    {_id, empty} = seed_grant(agent, [])
    requirement = insert(:requirement)
    uri = "rinto://requirement/#{requirement.id}"

    binding = %{
      "requirement_id" => requirement.id,
      "issue_id" => Ecto.UUID.generate(),
      "workspace_slug" => "test-workspace"
    }

    for credential <- [token, empty] do
      assert %{status: 200, body: %{"result" => discovery}} =
               mcp(base, credential, "server/discover")

      assert_no_business_capabilities(discovery)
      assert names(mcp(base, credential, "tools/list")) == []

      for {method, family} <- [
            {"prompts/list", "prompts"},
            {"resources/list", "resources"},
            {"resources/templates/list", "resourceTemplates"}
          ] do
        assert %{status: 200, body: %{"result" => %{^family => []}}} =
                 mcp(base, credential, method)
      end
    end

    before_writes = Repo.aggregate(Review, :count)
    unavailable = rejection(call(base, token, "unregistered_tool"))

    for name <- @legacy_fact_names ++ @all_published_names do
      assert rejection(call(base, token, name)) == unavailable
    end

    for {name, args} <- [
          {"schedule", %{}},
          {"history", %{}},
          {"calibration", %{}},
          {"guide", %{"name" => "rinto-task-execution"}},
          {"task_list", %{}},
          {"project_list", %{}},
          {"reference_read", %{"uri" => uri}},
          {"workset_create", %{"title" => "Not created"}},
          {"review_create", %{"title" => "Not created by alias"}},
          {"requirement-bind_multica_issue", binding},
          {"requirement_set_estimate", estimate_group(requirement.id, 15, 30, 60, 3, 2)}
        ] do
      assert rejection(call(base, token, name, args)) == unavailable
    end

    assert Repo.aggregate(Review, :count) == before_writes
    assert Requirements.list_multica_issues(requirement) == []

    for {name, args} <- [
          {"review_habit_candidates", %{"source" => "RINTO-132"}},
          {"skill-prepare", %{"habit_ids" => UUIDv7.generate()}}
        ] do
      assert %{status: 200, body: %{"error" => %{"code" => -32_602}}} =
               mcp(base, token, "prompts/get", %{"name" => name, "arguments" => args})
    end

    assert %{body: %{"error" => %{"data" => %{"fastestmcp" => %{"code" => "not_found"}}}}} =
             mcp(base, token, "resources/read", %{"uri" => uri})

    assert %{status: 401} = call(base, "invalid", "workset_create", %{"title" => "Not created"})

    assert %{status: 401} =
             mcp(base, "invalid", "prompts/get", %{"name" => "skill-prepare"})

    assert %{status: 401} = mcp(base, "invalid", "resources/read", %{"uri" => uri})

    assert %{status: 200, body: %{"tokens" => listed}} = web(base, :get, @management)

    assert %{
             "status" => "active",
             "capability_keys" => [],
             "write_block" => "unknown_key",
             "unknown_capability_keys" => keys
           } =
             Enum.find(listed, &(&1["id"] == id))

    assert keys == Enum.sort(grants)

    assert %{status: 200} = web(base, :get, "/api/v1/actors/me")
  end

  test "only the approved requirement names work, with one grant per action", %{base: base} do
    agent = insert(:multica_agent)
    {_, ungranted} = seed_grant(agent, [])
    unavailable = rejection(call(base, ungranted, "unregistered_tool"))

    for {name, key} <- @requirement_grants do
      {_, token} = seed_grant(agent, [key])
      assert names(mcp(base, token, "tools/list")) == [name]
      assert {200, -32_602} = rejection(call(base, token, name, %{unexpected: true}))

      for other <- @requirement_names -- [name],
          do: assert(rejection(call(base, token, other)) == unavailable)

      if key != "tool:" <> name do
        assert rejection(call(base, token, String.replace_prefix(key, "tool:", ""))) ==
                 unavailable

        {_, wrong} = seed_grant(agent, ["tool:" <> name])
        assert names(mcp(base, wrong, "tools/list")) == []
        assert rejection(call(base, wrong, name)) == unavailable
      end
    end

    id = insert(:requirement).id
    hidden = ~w(requirement_show requirement_status_log requirement_tracking reference_read)

    {token_id, token} =
      seed_grant(agent, ["tool:requirement_list" | Enum.map(hidden, &"tool:#{&1}")])

    assert names(mcp(base, token, "tools/list")) == ["requirement-list"]
    for name <- hidden, do: assert(rejection(call(base, token, name, %{id: id})) == unavailable)

    assert %{body: %{"error" => %{"data" => %{"fastestmcp" => %{"code" => "not_found"}}}}} =
             mcp(base, token, "resources/read", %{"uri" => "rinto://requirement/#{id}"})

    assert %{status: 204} = web(base, :delete, @management <> "/" <> token_id)
    assert %{status: 401} = mcp(base, token, "tools/list")
    assert %{status: 401} = call(base, token, "requirement-list")
  end

  test "public create, update, transition and bind keep separate effects and retry semantics", %{
    base: base
  } do
    {_, token} = seed_grant(insert(:multica_agent), Enum.map(@requirement_grants, &elem(&1, 1)))
    stub(RintoPMO.DocumentsMock, :list_documents, fn _ -> [] end)

    assert %{"id" => root, "result" => "created"} =
             value(
               call(base, token, "requirement-create", %{
                 title: "Root"
               })
             )

    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "status" => "backlog",
                 "status_sequence" => 1,
                 "effective_minutes" => +0.0,
                 "entries" => [
                   %{
                     "sequence" => 1,
                     "from_status" => nil,
                     "to_status" => "backlog",
                     "source" => "mcp",
                     "reported_minutes" => nil
                   }
                 ]
               }
             }
           } = web(base, :get, "/api/v1/requirements/#{root}/status-log")

    assert %{
             "id" => child,
             "body_revision_id" => child_base,
             "result" => "created",
             "parent_id" => ^root
           } =
             value(call(base, token, "requirement-create", %{title: "Leaf", parent_id: root}))

    assert {200, -32_602} =
             rejection(
               call(base, token, "requirement-update", %{
                 id: child,
                 title: "Rejected",
                 status: "in_design"
               })
             )

    assert %{title: "Leaf", status: :backlog, status_sequence: 1} =
             Requirements.get_requirement!(child)

    assert %{"result" => "updated", "priority" => 1} =
             value(
               call(base, token, "requirement-update", %{
                 id: child,
                 description: "Scope",
                 base_body_revision_id: child_base,
                 priority: 1
               })
             )

    args = %{
      id: child,
      command_id: UUIDv7.generate(),
      expected_sequence: 1,
      to_status: "in_design"
    }

    first = value(call(base, token, "requirement-transition", args))
    assert %{"sequence" => 2, "to_status" => "in_design"} = first
    assert value(call(base, token, "requirement-transition", args)) == first
    assert Enum.map(Requirements.Lifecycle.entries(child), & &1.sequence) == [1, 2]

    binding = %{
      requirement_id: child,
      issue_id: UUIDv7.generate(),
      workspace_slug: "test-workspace"
    }

    assert rejection(call(base, token, "bind_requirement_issue", binding)) ==
             rejection(call(base, token, "unregistered_tool"))

    assert Requirements.list_multica_issues(Repo.get!(Requirement, child)) == []

    expected_binding = %{"requirement_id" => child, "issue_id" => binding.issue_id}
    assert value(call(base, token, "requirement-bind_multica_issue", binding)) == expected_binding

    assert value(
             call(base, token, "requirement-bind_multica_issue", %{
               binding
               | workspace_slug: "another"
             })
           ) == expected_binding

    requirement = Repo.get!(Requirement, child)

    assert [%{issue_id: issue, workspace_slug: "test-workspace"}] =
             Requirements.list_multica_issues(requirement)

    assert issue == binding.issue_id
    assert %{status: :in_design, status_sequence: 2} = requirement
  end

  test "MCP discovers six states and REST can verify the original reported command", %{
    base: base
  } do
    {_, token} = seed_grant(insert(:multica_agent), ["tool:requirement_transition"])
    {_, read_only} = seed_grant(insert(:multica_agent), [resource_grant("requirement")])
    id = create_requirement_http(base, %{title: "MCP transition contract"})
    log_path = "/api/v1/requirements/#{id}/status-log"
    tool = "requirement-transition"
    statuses = ~w(backlog in_design todo in_progress done cancelled)

    assert %{status: 200, body: %{"result" => %{"tools" => [descriptor]}}} =
             mcp(base, token, "tools/list")

    assert %{
             "name" => ^tool,
             "annotations" => %{"idempotentHint" => true},
             "inputSchema" => %{
               "additionalProperties" => false,
               "required" => required,
               "properties" =>
                 %{
                   "to_status" => %{"enum" => enum},
                   "minutes" => %{"minimum" => 0, "maximum" => 2_147_483_647}
                 } = props
             }
           } = descriptor

    assert Enum.sort(enum) == Enum.sort(statuses)
    refute "minutes" in required
    refute Map.has_key?(props, "review_evidence")

    args = %{id: id, command_id: UUIDv7.generate(), expected_sequence: 1, to_status: "in_design"}
    assert names(mcp(base, read_only, "tools/list")) == []

    assert rejection(call(base, read_only, tool, args)) ==
             rejection(call(base, read_only, "unregistered_tool", args))

    for invalid <-
          ~w(waiting_analysis analyzing waiting_execution executing waiting_acceptance accepting completed failed) do
      rejected = tool_error(call(base, token, tool, %{args | to_status: invalid}))
      assert rejected =~ "422 (validation_error)"
      assert rejected =~ "must be one of: " <> Enum.join(statuses, ", ")
    end

    assert {200, -32_602} =
             rejection(call(base, token, tool, Map.put(args, :review_evidence, %{})))

    assert {200, -32_602} = rejection(call(base, token, tool, Map.put(args, :minutes, nil)))
    assert %{"sequence" => 2} = value(call(base, token, tool, args))

    command_id = UUIDv7.generate()
    close = %{args | command_id: command_id, expected_sequence: 2, to_status: "done"}
    close = Map.put(close, :minutes, 0)

    assert %{"sequence" => 3, "reported_minutes" => 0, "source" => "mcp"} =
             receipt = value(call(base, token, tool, close))

    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "status_sequence" => 3,
                 "effective_minutes" => +0.0,
                 "entries" => entries
               }
             }
           } = web(base, :get, log_path)

    assert Enum.filter(entries, &(&1["command_id"] == command_id)) == [receipt]
  end

  test "unknown MCP outcome: stop writing on denied or missing receipts, then find the late original",
       %{base: base} do
    {_, token} = seed_grant(insert(:multica_agent), ["tool:requirement_transition"])
    id = create_requirement_http(base, %{title: "Late MCP transition"})
    path = "/api/v1/requirements/#{id}"
    log = path <> "/status-log"
    open = %{command_id: UUIDv7.generate(), expected_sequence: 1, to_status: "in_design"}
    assert %{status: 200} = web(base, :post, path <> "/transitions", open)

    command_id = UUIDv7.generate()

    close = %{
      id: id,
      command_id: command_id,
      expected_sequence: 2,
      to_status: "todo",
      minutes: 25
    }

    attempts = :atomics.new(1, [])
    client = self()
    delayed = delayed_transition_endpoint(client, attempts)

    # The caller's deadline expires after HTTP ingress, before dispatch. The
    # transport still owns the original request; never use its reply to reconcile.
    transport =
      Task.Supervisor.async(start_supervised!(Task.Supervisor), fn ->
        call(delayed, token, "requirement-transition", close)
        :reply_discarded
      end)

    assert_receive {:transition_pending, handler}, 5_000
    assert Task.yield(transport, 0) == nil

    assert names(mcp(delayed, token, "tools/list")) == ["requirement-transition"]
    assert %{status: 401} = web(delayed, :get, log, nil, nil)
    assert :atomics.get(attempts, 1) == 1

    assert %{status: 200, body: %{"data" => %{"status_sequence" => 2, "entries" => earlier}}} =
             web(delayed, :get, log)

    refute Enum.any?(earlier, &(&1["command_id"] == command_id))
    assert :atomics.get(attempts, 1) == 1

    send(handler, :deliver_original)
    assert Task.await(transport, 5_000) == :reply_discarded

    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "entries" => entries,
                 "status_sequence" => 3,
                 "effective_minutes" => 25.0
               }
             }
           } = web(delayed, :get, log)

    assert [
             %{
               "sequence" => 3,
               "source" => "mcp",
               "to_status" => "todo",
               "reported_minutes" => 25
             } = receipt
           ] =
             Enum.filter(entries, &(&1["command_id"] == command_id))

    assert entries == earlier ++ [receipt]
    assert :atomics.get(attempts, 1) == 1
  end

  # Count at the HTTP boundary, not from log rows: an idempotent retry
  # would also produce just one row. Hold only the first tools/call.
  defp delayed_transition_endpoint(client, attempts) do
    listen(fn conn, _opts ->
      if Plug.Conn.get_req_header(conn, "mcp-method") == ["tools/call"] and
           :atomics.add_get(attempts, 1, 1) == 1 do
        send(client, {:transition_pending, self()})

        receive do
          :deliver_original -> :ok
        after
          10_000 -> raise "timed out waiting to release the original MCP request"
        end
      end

      @endpoint.call(conn, @endpoint.init([]))
    end)
  end

  test "MCP status arrays match any listed status before sorting and pagination", %{base: base} do
    {_, token} = seed_grant(insert(:multica_agent), ["tool:requirement_list"])

    seed = fn title, status, priority ->
      insert(:requirement, title: title, status: status, priority: priority).id
    end

    first = seed.("Status filter A", :in_design, 2)
    second = seed.("Status filter B", :backlog, 3)
    seed.("Status filter C", :done, 1)
    cancelled = seed.("Status filter D", :cancelled, 1)
    seed.("Other name", :in_design, 1)

    tool = "requirement-list"

    filters = %{
      name: "Status filter",
      sort: "priority",
      status: ["backlog", "in_design"]
    }

    assert %{"requirements" => [%{"id" => ^first}, %{"id" => ^second}]} =
             value(call(base, token, tool, filters))

    assert %{"requirements" => [%{"id" => ^first}]} =
             value(call(base, token, tool, Map.put(filters, :limit, 1)))

    assert %{"requirements" => [%{"id" => ^second}]} =
             value(call(base, token, tool, Map.merge(filters, %{limit: 1, offset: 1})))

    assert %{"requirements" => [%{"id" => ^second}]} =
             value(call(base, token, tool, %{filters | status: "backlog"}))

    assert %{"requirements" => [%{"id" => ^cancelled}]} =
             value(call(base, token, tool, %{filters | status: "cancelled"}))

    for invalid <- [
          [],
          ["in_design", "unknown"],
          ["in_design", nil],
          nil,
          "failed",
          ["cancelled", "failed"],
          "completed",
          ["done", "waiting_analysis"],
          List.duplicate("todo", 7)
        ] do
      assert {200, -32_602} = rejection(call(base, token, tool, %{filters | status: invalid}))
    end

    assert %{status: 400} =
             web(base, :get, "/api/v1/requirements?status%5B%5D=in_design")
  end

  test "only executing first-child creation clears an estimated and scheduled leaf", %{base: base} do
    stub_with(RintoPMO.DocumentsMock, Documents)

    {_, planner} =
      seed_grant(
        insert(:multica_agent),
        ~w(tool:requirement_set_estimate tool:requirement-schedule)
      )

    [a, b] =
      ids =
      for _ <- 1..2 do
        id = insert(:requirement).id

        assert %{"expected" => 60} =
                 value(
                   call(
                     base,
                     planner,
                     "requirement-set_estimate",
                     estimate_group(id, 60, 60, 60, 3, 2)
                   )
                 )

        assert %{"added_count" => 1} =
                 value(
                   call(base, planner, "requirement-schedule", %{
                     id: id,
                     planned_start_on: "2026-10-19"
                   })
                 )

        id
      end

    snapshot = fn id ->
      req = Repo.get!(Requirement, id)

      slots =
        Repo.all(
          from(slot in RintoPMO.Requirements.Scheduling.Allocation,
            where: slot.requirement_id == ^id
          )
        )

      {req.estimate_likely, req.planned_start_on, slots}
    end

    assert [{60, %Date{}, [_]}, {60, %Date{}, [_]}] = before = Enum.map(ids, snapshot)
    catalog = web(base, :get, @management <> "/catalog").body

    assert %{status: 201, body: %{"token" => writer}} =
             web(base, :post, @management, %{
               actor_id: insert(:multica_agent).id,
               catalog_version: catalog["catalog_version"],
               capability_keys: cell(catalog, "requirement", "write")
             })

    assert names(mcp(base, writer, "tools/list")) == ~w(requirement-create requirement-update)
    assert Enum.map(ids, snapshot) == before

    assert %{"id" => ^a} =
             value(call(base, writer, "requirement-update", %{id: a, priority: 2}))

    assert Enum.map(ids, snapshot) == before

    assert %{"parent_id" => ^b} =
             value(call(base, writer, "requirement-create", %{parent_id: b, title: "Child"}))

    assert snapshot.(b) == {nil, nil, []}
    assert snapshot.(a) == hd(before)
  end

  test "MCP schedules a taskless leaf once and lists the same daily allocations as REST", %{
    base: base
  } do
    {_, token} = seed_grant(insert(:multica_agent), Enum.map(@requirement_grants, &elem(&1, 1)))
    root = insert(:requirement)
    attrs = [parent_id: root.id]
    leaf = insert(:requirement, attrs ++ [title: "Security export", priority: 2])
    backlog = insert(:requirement, attrs ++ [title: "Security follow-up", priority: 2])
    other = insert(:requirement, attrs ++ [title: "Security review", priority: 1])
    assert {:ok, label} = RintoPMO.PropertyFixture.label("area", "security")
    assert {:ok, review} = RintoPMO.PropertyFixture.label("phase", "review")

    for requirement <- [leaf, backlog, other],
        do: assert({:ok, _} = Requirements.bind_label(requirement.id, label.id))

    assert {:ok, _} = Requirements.bind_label(leaf.id, review.id)

    id = leaf.id
    requested = "2026-10-16"
    start = "2026-10-19"
    finish = "2026-10-20"
    assert {:ok, _} = Calendar.put_leave(~D[2026-10-16], 420)

    assert %{"expected" => 600} =
             value(
               call(
                 base,
                 token,
                 "requirement-set_estimate",
                 estimate_group(id, 600, 600, 600, 5, 2)
               )
             )

    assert tool_error(call(base, token, "requirement-schedule", %{id: root.id})) =~
             "must be a leaf"

    assert %{"added_count" => 0, "skipped" => [%{"reason" => "unestimated"}]} =
             value(call(base, token, "requirement-schedule", %{id: backlog.id}))

    assert %{
             "added_count" => 1,
             "added" => [%{"requirement_id" => ^id, "planned_start_on" => ^requested}]
           } =
             value(
               call(base, token, "requirement-schedule", %{id: id, planned_start_on: requested})
             )

    assert %{
             "added_count" => 0,
             "skipped" => [%{"requirement_id" => ^id, "reason" => "already_scheduled"}]
           } =
             value(call(base, token, "requirement-schedule", %{id: id, planned_start_on: finish}))

    filters = %{
      name: "SECURITY",
      status: "backlog",
      label_ids: label.id,
      sort: "priority"
    }

    assert %{"requirements" => [%{"id" => best} | pending]} =
             value(call(base, token, "requirement-list", filters))

    assert best == other.id
    assert backlog.id in Enum.map(pending, & &1["id"])

    query =
      Map.merge(filters, %{
        status: ["backlog", "in_design"],
        scheduled_from: requested,
        scheduled_to: finish,
        limit: 1
      })

    assert %{"requirements" => [%{"id" => ^id, "uri" => uri, "allocations" => slots}]} =
             value(call(base, token, "requirement-list", query))

    assert uri == "rinto://requirement/#{id}"
    assert [%{"day" => ^start, "minutes" => 480}, %{"day" => ^finish, "minutes" => 120}] = slots

    assert %{status: 200, body: %{"data" => [%{"id" => ^id, "allocations" => ^slots}]}} =
             web(
               base,
               :get,
               "/api/v1/requirements?parent_id=all&scheduled_from=#{requested}&scheduled_to=#{finish}"
             )

    assert %{"requirements" => [%{"id" => ^id, "allocations" => [%{"day" => ^finish}]}]} =
             value(call(base, token, "requirement-list", %{query | scheduled_from: finish}))

    assert %{"requirements" => []} =
             value(call(base, token, "requirement-list", %{query | scheduled_to: requested}))

    assert %{"requirements" => [%{"id" => ^id}]} =
             value(
               call(
                 base,
                 token,
                 "requirement-list",
                 Map.merge(filters, %{
                   priority: 2,
                   label_match: "all",
                   label_ids: "#{label.id},#{review.id}"
                 })
               )
             )

    assert tool_error(call(base, token, "requirement-list", %{scheduled_from: requested})) =~
             "supply scheduled_from and scheduled_to together"

    assert %{status: :backlog, status_sequence: 1} = Repo.get!(Requirement, id)
    refute Repo.exists?(PMOTask)
  end

  test "two granted MCP writers replace a leaf estimate read through real REST HTTP", %{
    base: base
  } do
    tool = "requirement-set_estimate"
    {_id, first} = seed_grant(insert(:multica_agent), ["tool:requirement_set_estimate"])
    {_id, second} = seed_grant(insert(:multica_agent), ["tool:requirement_set_estimate"])

    assert %{
             status: 201,
             body: %{
               "data" => %{
                 "id" => id,
                 "updated_at" => initial_updated_at,
                 "body_revision_id" => initial_body
               }
             }
           } =
             web(base, :post, "/api/v1/requirements", %{
               title: "No task"
             })

    assert %{"expected" => 33, "complexity" => 1} =
             value(call(base, first, tool, estimate_group(id, 15, 30, 60, 3, 1)))

    assert %{"expected" => 65, "complexity" => 4} =
             value(call(base, second, tool, estimate_group(id, 30, 60, 120, 5, 4)))

    path = "/api/v1/requirements/#{id}"
    last = estimate_group(id, 30, 60, 120, 5, 4) |> Map.delete("id") |> Map.put("expected", 65)

    assert %{
             status: 200,
             body: %{
               "data" => %{
                 "tracking" => %{"estimate" => ^last},
                 "updated_at" => ^initial_updated_at,
                 "workload" => %{"task_count" => 0}
               }
             }
           } =
             web(base, :get, path)

    assert %{
             status: 200,
             body: %{"data" => %{"status_sequence" => 1, "tracking" => %{"estimate" => ^last}}}
           } =
             web(base, :patch, path, %{title: "New title", base_body_revision_id: initial_body})

    assert %{status: 404} = web(base, :get, path <> "/estimate-history")

    assert Repo.all(RintoPMO.EventBus.Receipt) |> Enum.map(& &1.type) |> Enum.sort() ==
             ["requirement.created", "requirement.updated"]
  end

  test "R41-04 keeps estimated and unestimated completed leaves in the same parent scope",
       %{base: base} do
    {_id, token} = seed_grant(insert(:multica_agent), [resource_grant("requirement")])
    # Pin the observation to a single instant with the last log entry in the
    # future. The in_progress and done entries have the same timestamp.
    start = DateTime.add(DateTime.utc_now(), 1, :day)

    for {estimated?, expected, missing} <- [{true, 100, 0}, {false, 40, 1}] do
      parent = create_requirement_http(base, %{title: "P"})
      branch = create_requirement_http(base, %{parent_id: parent, title: "Intermediate"})
      a = create_requirement_http(base, %{parent_id: branch, title: "A"})
      b = create_requirement_http(base, %{parent_id: parent, title: "B"})
      if estimated?, do: set_estimate_http(base, a, 60)
      set_estimate_http(base, b, 40)

      advance_through_execution(base, a, start)
      before = requirement_tracking_http(base, token, parent)
      refute Map.has_key?(before, "failed_leaves")

      assert %{
               "effective_minutes" => 60.0,
               "total_leaves" => 2,
               "completed_leaves" => 0,
               "cancelled_leaves" => 0,
               "missing_estimates" => ^missing,
               "estimate" => estimate
             } = before

      assert estimate == %{
               "optimistic" => expected,
               "likely" => expected,
               "pessimistic" => expected,
               "expected" => expected
             }

      transition_at(base, a, 6, "done", DateTime.add(start, 60, :minute))
      assert requirement_tracking_http(base, token, parent) == %{before | "completed_leaves" => 1}

      assert %{status: 200, body: %{"data" => %{"status" => "done", "tracking" => leaf}}} =
               web(base, :get, "/api/v1/requirements/#{a}")

      assert is_nil(leaf["estimate"]) == not estimated?
    end
  end

  test "planning prompt and calibration grants can be issued and removed independently", %{
    base: base
  } do
    agent = insert(:multica_agent)

    assert %{status: 200, body: %{"prompts" => prompts, "tools" => tools}} =
             web(base, :get, @management <> "/catalog")

    prompt = Enum.find(prompts, &(&1["key"] == @prompt_grant))

    assert %{
             "name" => @estimate_prompt,
             "kind" => "prompt",
             "key" => @prompt_grant,
             "aliases" => []
           } = prompt

    assert %{
             "name" => @calibration,
             "kind" => "tool",
             "key" => @calibration_grant,
             "aliases" => []
           } = Enum.find(tools, &(&1["key"] == @calibration_grant))

    assert %{status: 201, body: %{"credential" => %{"id" => id}, "token" => token}} =
             web(base, :post, @management, %{actor_id: agent.id, capability_keys: [@prompt_grant]})

    check_planning_access(base, token, true, false)

    for {keys, prompt?, tool?} <- [
          {[@prompt_grant, @calibration_grant], true, true},
          {[@calibration_grant], false, true},
          {[@prompt_grant], true, false},
          {[], false, false}
        ] do
      assert %{status: 200, body: %{"credential" => %{"capability_keys" => ^keys}}} =
               web(base, :patch, @management <> "/" <> id, %{capability_keys: keys})

      check_planning_access(base, token, prompt?, tool?)
    end
  end

  defp check_planning_access(base, token, prompt?, tool?) do
    assert %{status: 200, body: %{"result" => %{"capabilities" => advertised}}} =
             mcp(base, token, "server/discover")

    assert Map.has_key?(advertised, "prompts") == prompt?
    assert Map.has_key?(advertised, "tools") == tool?

    assert %{status: 200, body: %{"result" => %{"prompts" => prompts}}} =
             mcp(base, token, "prompts/list")

    assert Enum.map(prompts, & &1["name"]) == if(prompt?, do: [@estimate_prompt], else: [])
    assert names(mcp(base, token, "tools/list")) == if(tool?, do: [@calibration], else: [])

    result = mcp(base, token, "prompts/get", %{"name" => @estimate_prompt})

    if prompt? do
      assert %{body: %{"result" => %{"messages" => [%{"content" => %{"text" => guide}}]}}} =
               result

      assert guide =~ "叶子需求基准估算 · v1"
      assert guide =~ "1/2/3/5/8/13/21"
      assert guide =~ "1–5"
      assert guide =~ "O ≤ L ≤ P"
      assert guide =~ "父需求不另给估值"
    else
      assert rejection(result) ==
               rejection(mcp(base, token, "prompts/get", %{"name" => "unknown"}))
    end

    if tool? do
      assert %{"overall" => %{"total" => 0}} = value(call(base, token, @calibration))
    else
      assert rejection(call(base, token, @calibration)) ==
               rejection(call(base, token, "unregistered_tool"))
    end
  end

  test "calibration reads current leaf facts and keeps absolute errors when biases cancel", %{
    base: base
  } do
    {_id, token} = seed_grant(insert(:multica_agent), [@calibration_grant])
    {:ok, api} = RintoPMO.PropertyFixture.label("area", "API")
    {:ok, ui} = RintoPMO.PropertyFixture.label("area", "UI")
    day = Date.add(Date.utc_today(), 2)
    start = DateTime.new!(Date.add(day, -1), ~T[15:00:00.000000])
    accepting = DateTime.new!(day, ~T[08:00:00.000000])
    parent = create_requirement_http(base, %{title: "Grouped"})
    a = create_requirement_http(base, %{parent_id: parent, title: "Small"})
    b = create_requirement_http(base, %{parent_id: parent, title: "Large"})
    c = create_requirement_http(base, %{title: "Overnight"})
    archived = create_requirement_http(base, %{title: "Archived"})
    cancelled = create_requirement_http(base, %{title: "Cancelled"})
    other = create_requirement_http(base, %{title: "Other"})
    filters = %{from: Date.to_iso8601(day), to: Date.to_iso8601(day)}

    insert(:task, requirement_id: a, status: :done)
    set_estimate_http(base, a, 100, 3, 5)
    set_estimate_http(base, a, 20, 3, 1)
    set_estimate_http(base, b, 40, 3, 4)
    assert {:ok, _} = Requirements.bind_label(a, api.id)
    assert {:ok, _} = Requirements.bind_label(b, api.id)
    assert {:ok, _} = Requirements.bind_label(b, ui.id)
    assert {:ok, _} = Requirements.bind_label(parent, ui.id)
    transition_at(base, cancelled, 1, "cancelled", accepting)

    for id <- [a, b, archived, other],
        do: complete_for_calibration(base, id, start, accepting, {5, 20, 5})

    assert {:ok, _} = Requirements.archive_requirement(Repo.get!(Requirement, archived))

    # Parent completion is not a calibration sample.
    for {status, seq} <-
          Enum.with_index(
            ~w(in_design todo in_progress todo in_progress done),
            1
          ) do
      attrs = %{command_id: Ecto.UUID.generate(), expected_sequence: seq, to_status: status}

      assert %{status: 200, body: %{"data" => %{"id" => id}}} =
               web(base, :post, "/api/v1/requirements/#{parent}/transitions", attrs)

      Repo.get!(StatusEntry, id)
      |> Ecto.Changeset.change(occurred_at: accepting)
      |> Repo.update!()
    end

    assert %{"overall" => %{"total" => 3, "missing_estimate" => 1}} =
             value(call(base, token, @calibration, filters))

    assert %{
             "overall" => %{
               "total" => 2,
               "comparable" => 2,
               "missing_complexity" => 0,
               "expected_minutes" => 60,
               "actual_minutes" => 60.0,
               "actual_to_expected_ratio" => 1.0,
               "mean_absolute_error_minutes" => 10.0
             },
             "difficulty_complexity" => [
               %{"difficulty" => 3, "complexity" => 1, "total" => 1},
               %{"difficulty" => 3, "complexity" => 4, "total" => 1}
             ],
             "backtest" => %{"split_on" => nil, "computable" => false}
           } = value(call(base, token, @calibration, Map.put(filters, :label_ids, [api.id])))

    for {mode, total} <- [{"all", 1}, {"any", 2}] do
      filtered = Map.merge(filters, %{label_match: mode, label_ids: [api.id, ui.id, api.id]})

      assert %{"overall" => %{"total" => ^total}} =
               value(call(base, token, @calibration, filtered))
    end

    assert %{"overall" => %{"total" => 1}} =
             value(call(base, token, @calibration, Map.merge(filters, %{label_ids: [ui.id]})))

    set_estimate_http(base, c, 90)
    complete_for_calibration(base, c, start, accepting, {15, 60, 15})
    before_query = {Repo.all(Requirement), Repo.all(StatusEntry)}

    assert %{"overall" => %{"total" => 4, "actual_minutes" => 150.0, "missing_estimate" => 1}} =
             value(call(base, token, @calibration, filters))

    assert before_query == {Repo.all(Requirement), Repo.all(StatusEntry)}

    # Reopen a different leaf. A previous completion is not a sample.
    transition_at(base, other, 7, "in_progress", DateTime.add(accepting, 30, :minute))

    assert %{"overall" => %{"total" => 3}} =
             value(call(base, token, @calibration, filters))

    # Complete again on the next UTC day. The first completion remains out
    # of the original window and the new window includes the rework.
    set_estimate_http(base, other, 40)
    next_day = DateTime.add(accepting, 1, :day)
    transition_at(base, other, 8, "todo", DateTime.add(accepting, 40, :minute))
    transition_at(base, other, 9, "in_progress", next_day)
    transition_at(base, other, 10, "done", next_day)

    assert %{"overall" => %{"total" => 3}} =
             value(call(base, token, @calibration, filters))

    next_date = next_day |> DateTime.to_date() |> Date.to_iso8601()
    later = %{from: next_date, to: next_date}

    assert %{"overall" => %{"total" => 1, "expected_minutes" => 40, "actual_minutes" => 40.0}} =
             value(call(base, token, @calibration, later))

    # An incomplete log is a missing actual, not a zero or a batch share.
    Repo.get_by!(StatusEntry, requirement_id: c, sequence: 3) |> Repo.delete!()

    assert %{
             "overall" => %{
               "total" => 3,
               "comparable" => 2,
               "missing_actual" => 1,
               "actual_minutes" => 60.0
             }
           } =
             value(call(base, token, @calibration, filters))
  end

  test "persisted REST estimates flow through leaf completion to disjoint-cohort calibration", %{
    base: base
  } do
    {_id, token} = seed_grant(insert(:multica_agent), [@calibration_grant])
    early = create_requirement_http(base, %{title: "Fit"})
    late = create_requirement_http(base, %{title: "Compare"})

    unestimated =
      create_requirement_http(base, %{title: "No estimate"})

    assert leaf_estimate_http(base, unestimated) == nil

    set_estimate_http(base, early, 35, 2, 2)
    set_estimate_http(base, late, 75, 3, 2)

    assert %{"difficulty" => 2, "complexity" => 2, "expected" => 35} =
             leaf_estimate_http(base, early)

    assert %{"difficulty" => 3, "complexity" => 2, "expected" => 75} =
             saved = leaf_estimate_http(base, late)

    rejected = estimate_group(late, 60, 60, 60, 5, 6) |> Map.delete("id")

    for attrs <- [Map.delete(rejected, "complexity"), rejected] do
      assert %{status: 422, body: %{"error" => "invalid_requirement_estimate"}} =
               web(base, :put, "/api/v1/requirements/#{late}/estimate", attrs)

      assert leaf_estimate_http(base, late) == saved
    end

    early_date = Date.add(Date.utc_today(), 2)
    late_date = Date.add(early_date, 1)
    early_accepting = DateTime.new!(early_date, ~T[12:00:00.000000])
    late_accepting = DateTime.new!(late_date, ~T[12:00:00.000000])

    complete_for_calibration(
      base,
      early,
      DateTime.add(early_accepting, -3, :hour),
      early_accepting,
      {10, 25, 5}
    )

    complete_for_calibration(
      base,
      late,
      DateTime.add(late_accepting, -3, :hour),
      late_accepting,
      {15, 45, 5}
    )

    complete_for_calibration(
      base,
      unestimated,
      DateTime.add(late_accepting, -3, :hour),
      late_accepting,
      {10, 20, 5}
    )

    assert leaf_estimate_http(base, late) == saved
    assert leaf_estimate_http(base, unestimated) == nil

    split = Date.to_iso8601(late_date)

    filters = %{
      from: Date.to_iso8601(early_date),
      to: split,
      split_on: split
    }

    report = value(call(base, token, @calibration, filters))
    refute Map.has_key?(report, "complexity_available")

    assert %{
             "overall" => %{
               "total" => 3,
               "comparable" => 2,
               "missing_estimate" => 1,
               "missing_complexity" => 1
             },
             "difficulty_complexity" => [
               %{"difficulty" => 2, "complexity" => 2, "total" => 1, "actual_minutes" => 40.0},
               %{"difficulty" => 3, "complexity" => 2, "total" => 1, "actual_minutes" => 65.0},
               %{"difficulty" => nil, "complexity" => nil, "total" => 1, "comparable" => 0}
             ],
             "backtest" => %{
               "split_on" => ^split,
               "early_samples" => 1,
               "late_samples" => 1,
               "computable" => true,
               "minutes_per_point" => 10.0,
               "product_mae_minutes" => 5.0,
               "pert_mae_minutes" => 10.0
             }
           } = report

    # Only the late cohort gains another 15 effective minutes on the same UTC date.
    transition_at(base, late, 7, "in_progress", DateTime.add(late_accepting, 1, :hour))
    worked = DateTime.add(late_accepting, 75, :minute)
    transition_at(base, late, 8, "todo", worked)
    transition_at(base, late, 9, "in_progress", worked)
    transition_at(base, late, 10, "done", worked)

    assert %{
             "backtest" => %{
               "early_samples" => 1,
               "late_samples" => 1,
               "minutes_per_point" => 10.0,
               "product_mae_minutes" => 20.0,
               "pert_mae_minutes" => 5.0
             }
           } =
             value(call(base, token, @calibration, filters))
  end

  defp leaf_estimate_http(base, id) do
    assert %{status: 200, body: %{"data" => %{"estimate" => estimate}}} =
             web(base, :get, "/api/v1/requirements/#{id}/tracking")

    estimate
  end

  test "calibration rejects invalid windows and returns null metrics for an empty scope", %{
    base: base
  } do
    {_id, token} = seed_grant(insert(:multica_agent), [@calibration_grant])

    for filters <- [
          %{from: "2026-02-30"},
          %{to: 42},
          %{from: "2026-03-01", to: "2026-02-01"},
          %{from: "2024-01-01", to: "2026-01-02"},
          %{from: "2026-01-01", to: "2026-01-10", split_on: "2026-01-01"},
          %{project_id: "not a UUID"},
          %{label_ids: ["not a UUID"]},
          %{label_match: "both"},
          %{requirement_id: Ecto.UUID.generate()}
        ] do
      assert %{status: 200, body: body} = call(base, token, @calibration, filters)

      assert match?(%{"error" => %{"code" => -32_602}}, body) or
               match?(%{"result" => %{"isError" => true}}, body)
    end

    args = %{to: "2026-03-31", label_ids: []}

    assert %{
             "filters" => %{"from" => "2026-01-07", "to" => "2026-03-31", "label_ids" => []},
             "overall" => %{
               "total" => 0,
               "actual_to_expected_ratio" => nil,
               "mean_absolute_error_minutes" => nil
             },
             "weeks" => [],
             "difficulty_complexity" => [],
             "backtest" => %{
               "split_on" => "2026-02-18",
               "computable" => false,
               "early_samples" => 0,
               "late_samples" => 0,
               "minutes_per_point" => nil,
               "product_mae_minutes" => nil,
               "pert_mae_minutes" => nil
             }
           } = value(call(base, token, @calibration, args))
  end

  defp complete_for_calibration(base, id, start, accepting, {analysis, execution, acceptance}) do
    analyzed = DateTime.add(start, analysis, :minute)

    steps = [
      {"in_design", start},
      {"todo", analyzed},
      {"in_progress", analyzed},
      {"todo", DateTime.add(analyzed, execution, :minute)},
      {"in_progress", accepting},
      {"done", DateTime.add(accepting, acceptance, :minute)}
    ]

    for {{status, at}, seq} <- Enum.with_index(steps, 1),
        do: transition_at(base, id, seq, status, at)
  end

  defp create_requirement_http(base, params) do
    assert %{status: 201, body: %{"data" => %{"id" => id}}} =
             web(base, :post, "/api/v1/requirements", params)

    id
  end

  defp set_estimate_http(base, id, minutes, difficulty \\ 3, complexity \\ 2) do
    group =
      estimate_group(id, minutes, minutes, minutes, difficulty, complexity) |> Map.delete("id")

    saved = Map.put(group, "expected", minutes)

    assert %{status: 200, body: %{"data" => ^saved}} =
             web(base, :put, "/api/v1/requirements/#{id}/estimate", group)
  end

  defp advance_through_execution(base, id, start) do
    steps = [
      {"in_design", 0},
      {"todo", 15},
      {"in_progress", 15},
      {"todo", 60},
      {"in_progress", 60}
    ]

    for {{status, minutes}, sequence} <- Enum.with_index(steps, 1) do
      transition_at(base, id, sequence, status, DateTime.add(start, minutes, :minute))
    end
  end

  defp transition_at(base, id, seq, status, timestamp) do
    attrs = %{command_id: Ecto.UUID.generate(), expected_sequence: seq, to_status: status}

    assert %{status: 200, body: %{"data" => %{"id" => entry_id}}} =
             web(base, :post, "/api/v1/requirements/#{id}/transitions", attrs)

    Repo.get!(StatusEntry, entry_id)
    |> Ecto.Changeset.change(occurred_at: timestamp)
    |> Repo.update!()
  end

  defp requirement_tracking_http(base, token, id) do
    path = "/api/v1/requirements/#{id}"
    assert %{status: 200, body: %{"data" => tracking}} = web(base, :get, path <> "/tracking")

    assert %{
             status: 200,
             body: %{"data" => %{"status" => "backlog", "tracking" => ^tracking}}
           } =
             web(base, :get, path)

    assert %{status: 200, body: %{"data" => list}} =
             web(base, :get, "/api/v1/requirements?parent_id=all")

    assert %{"tracking" => ^tracking} = Enum.find(list, &(&1["id"] == id))
    uri = "rinto://requirement/#{id}"
    assert %{"tracking" => ^tracking} = resource_value(base, token, uri, uri)
    tracking
  end

  defp estimate_group(id, o, l, p, d, c),
    do: %{
      "id" => id,
      "optimistic" => o,
      "likely" => l,
      "pessimistic" => p,
      "difficulty" => d,
      "complexity" => c
    }

  test "legacy negotiation and credential revocation still work for a token without published grants",
       %{
         base: base
       } do
    {id, token} = seed_grant(insert(:multica_agent), ["tool:task_list"])

    assert %{
             status: 200,
             body: %{"result" => %{"serverInfo" => %{"name" => _}} = initialized},
             headers: %{"mcp-session-id" => [session]}
           } =
             mcp(
               base,
               token,
               "initialize",
               %{
                 "protocolVersion" => @legacy,
                 "capabilities" => %{},
                 "clientInfo" => %{"name" => "rinto-test", "version" => "1"}
               },
               version: @legacy
             )

    assert_no_business_capabilities(initialized)
    opts = [version: @legacy, session: session]

    assert %{status: 202} =
             mcp(base, token, "notifications/initialized", %{}, opts ++ [notification: true])

    assert %{status: 200} = mcp(base, token, "ping", %{}, opts)
    assert {_status, -32_601} = rejection(mcp(base, token, "tools/list", %{}, opts))
    assert %{status: 204} = web(base, :delete, @management <> "/" <> id)
    assert %{status: 401} = mcp(base, token, "ping", %{}, opts)
  end

  test "an explicitly issued Fact v2 credential lists and calls only its granted tool", %{
    base: base
  } do
    agent = insert(:multica_agent)
    payload = %{actor_id: agent.id, capability_keys: ["tool:fact-list"]}

    assert %{
             status: 201,
             body: %{"credential" => %{"id" => id}, "token" => token}
           } = web(base, :post, @management, payload)

    assert %{status: 200, body: %{"result" => %{"capabilities" => %{"tools" => _}}}} =
             mcp(base, token, "server/discover")

    assert names(mcp(base, token, "tools/list")) == ["fact-list"]
    assert value(call(base, token, "fact-list")) == []
    unavailable = rejection(call(base, token, "unregistered_tool"))

    assert %{
             status: 200,
             body: %{"result" => %{"capabilities" => %{"tools" => _}}},
             headers: %{"mcp-session-id" => [session]}
           } =
             mcp(
               base,
               token,
               "initialize",
               %{
                 "protocolVersion" => @legacy,
                 "capabilities" => %{},
                 "clientInfo" => %{"name" => "rinto-test", "version" => "1"}
               },
               version: @legacy
             )

    opts = [version: @legacy, session: session]

    assert %{status: 202} =
             mcp(base, token, "notifications/initialized", %{}, opts ++ [notification: true])

    assert names(mcp(base, token, "tools/list", %{}, opts)) == ["fact-list"]

    for hidden <-
          (@all_published_names -- ["fact-list"]) ++
            @legacy_fact_names ++
            ~w(project_list fact-request_exploration fact_request_exploration) do
      assert rejection(call(base, token, hidden)) == unavailable
    end

    assert %{status: 204} = web(base, :delete, @management <> "/" <> id)
    assert %{status: 401} = call(base, token, "fact-list")
  end

  test "actor metadata updates do not invalidate the credential's existing MCP session", %{
    base: base
  } do
    actor = insert(:multica_agent)
    {_, token} = seed_grant(actor, ["tool:fact-list"])
    opts = legacy_session(base, token)
    params = %{"name" => "fact-list", "arguments" => %{}}

    request = fn ->
      response = mcp(base, token, "tools/call", params, opts)
      %{response | body: rpc_body(response.body)}
    end

    assert value(request.()) == []

    actor
    |> Ecto.Changeset.change(
      name: "Renamed agent",
      description: "Refreshed agent description",
      avatar_url: "https://example.test/agent.png",
      updated_at: DateTime.add(actor.updated_at, 1, :second)
    )
    |> Repo.update!()

    assert value(request.()) == []
  end

  for state <- [:disabled, :archived] do
    test "#{state} actor is rejected in an existing MCP session", %{
      base: base,
      current_actor: human
    } do
      {actor, changes} =
        case unquote(state) do
          :disabled -> {human, [enabled: false]}
          :archived -> {insert(:multica_agent), [enabled: false, archived_at: DateTime.utc_now()]}
        end

      {_, token} = seed_grant(actor, ["tool:fact-list"])
      opts = legacy_session(base, token)

      assert names(mcp(base, token, "tools/list", %{}, opts)) == ["fact-list"]

      actor |> Ecto.Changeset.change(changes) |> Repo.update!()

      assert %{status: 401, headers: %{"www-authenticate" => [_]}} =
               mcp(base, token, "tools/list", %{}, opts)
    end
  end

  test "two credentials on one URL have independent discovery and dispatch; revoke invalidates the original session",
       %{base: base} do
    a = insert(:multica_agent)
    b = insert(:multica_agent)
    requirements = [insert(:requirement), insert(:requirement)]

    {a_id, a_token} = seed_grant(a, ["tool:requirement_list"])
    {_b_id, b_token} = seed_grant(b, ["tool:workset_list"])
    {_other_id, other_token} = seed_grant(a, ["tool:workset_list"])
    {_empty_id, empty_token} = seed_grant(a, [])

    assert names(mcp(base, a_token, "tools/list")) == ["requirement-list"]
    workset_read_names = ["draft_book-list"]
    assert names(mcp(base, b_token, "tools/list")) == workset_read_names
    assert names(mcp(base, other_token, "tools/list")) == workset_read_names
    assert names(mcp(base, empty_token, "tools/list")) == []

    assert %{status: 200, body: %{"result" => discovery}} = mcp(base, a_token, "server/discover")
    refute Map.has_key?(discovery["capabilities"], "resources")

    assert %{"requirements" => found} = value(call(base, a_token, "requirement-list"))
    assert Enum.sort(Enum.map(found, & &1["id"])) == Enum.sort(Enum.map(requirements, & &1.id))
    assert %{"draft_books" => []} = value(call(base, b_token, "draft_book-list"))

    unavailable = rejection(call(base, a_token, "unregistered_tool"))
    assert rejection(call(base, a_token, "draft_book-list")) == unavailable
    assert rejection(call(base, a_token, "review_list")) == unavailable
    assert rejection(call(base, b_token, "requirement-list")) == unavailable
    assert rejection(call(base, a_token, "mcp_token_issue")) == unavailable

    writes = Repo.aggregate(Review, :count)

    assert rejection(call(base, a_token, "review_create", %{"title" => "Not created"})) ==
             unavailable

    assert Repo.aggregate(Review, :count) == writes

    opts = legacy_session(base, a_token)
    assert names(mcp(base, a_token, "tools/list", %{}, opts)) == ["requirement-list"]

    assert %{status: 403, body: body} = mcp(base, other_token, "tools/list", %{}, opts)

    assert %{
             "error" => %{
               "code" => -32_004,
               "data" => %{"fastestmcp" => %{"code" => "forbidden"}}
             }
           } =
             rpc_body(body)

    assert %{status: 204} = web(base, :delete, @management <> "/" <> a_id)

    assert %{status: 401, headers: %{"www-authenticate" => [_]}} =
             mcp(base, a_token, "tools/list", %{}, opts)

    assert %{status: 401} = mcp(base, a_token, "server/discover")
    assert names(mcp(base, other_token, "tools/list")) == workset_read_names
  end

  test "attachment grants are independent and both old protocol names stay hidden",
       %{base: base, current_actor: human} do
    agent = insert(:multica_agent)
    {_, legacy_upload} = seed_grant(agent, ["tool:attachment_upload"])
    {download_id, download} = seed_grant(agent, [@download_grant])
    {_, empty} = seed_grant(agent, [])

    assert %{status: 201, body: %{"credential" => %{"id" => prepare_id}, "token" => prepare}} =
             web(base, :post, @management, %{
               actor_id: agent.id,
               capability_keys: [@prepare_grant]
             })

    assert names(mcp(base, prepare, "tools/list")) == [@prepare]
    assert names(mcp(base, download, "tools/list")) == [@download]

    attachment = insert(:attachment, extension: "pdf")
    download_args = %{uri: "rinto://attachment/#{attachment.id}.pdf"}
    prepare_args = %{content_type: "application/pdf", filename: "report"}
    unavailable = rejection(call(base, download, "unregistered_tool"))

    for token <- [legacy_upload, empty] do
      assert %{status: 200, body: %{"result" => handshake}} = mcp(base, token, "server/discover")
      assert_no_business_capabilities(handshake)
      assert names(mcp(base, token, "tools/list")) == []
      assert rejection(call(base, token, @download, download_args)) == unavailable
      assert rejection(call(base, token, @prepare, prepare_args)) == unavailable
    end

    assert rejection(call(base, prepare, @download, download_args)) == unavailable
    assert rejection(call(base, download, @prepare, prepare_args)) == unavailable

    assert rejection(call(base, download, "attachment_download_url", download_args)) ==
             unavailable

    assert rejection(call(base, legacy_upload, "attachment_upload", %{content_base64: "eA=="})) ==
             unavailable

    for extra <- [%{actor_id: human.id}, %{content_base64: "eA=="}] do
      assert %{body: %{"error" => %{"code" => -32_602}}} =
               call(base, prepare, @prepare, Map.merge(prepare_args, extra))
    end

    assert Repo.aggregate(Upload, :count) == 0
    assert Repo.aggregate(Attachment, :count) == 1

    response = call(base, prepare, @prepare, prepare_args)
    assert %{headers: %{"cache-control" => ["no-store"]}} = response

    assert %{"res_key" => upload_key, "upload" => %{"method" => "PUT", "headers" => headers}} =
             value(response)

    assert headers["if-none-match"] == "*"
    assert Repo.get!(Upload, Key.id(upload_key)).actor_id == agent.id

    response = call(base, download, @download, download_args)
    assert %{headers: %{"cache-control" => ["no-store"]}} = response
    assert %{"url" => url, "expires_in" => 300} = value(response)
    assert URI.parse(url).path == "/test-bucket/attachments/#{attachment.id}.pdf"

    for {id, token, name, args} <- [
          {prepare_id, prepare, @prepare, prepare_args},
          {download_id, download, @download, download_args}
        ] do
      assert %{status: 204} = web(base, :delete, @management <> "/" <> id)
      assert %{status: 401} = mcp(base, token, "tools/list")
      assert %{status: 401} = call(base, token, name, args)
    end

    assert Repo.aggregate(Upload, :count) == 1
  end

  test "upload reports a concrete unsupported COPY route without leaving an application",
       %{base: base} do
    storage = Application.fetch_env!(:rinto_pmo, Storage)

    Application.put_env(
      :rinto_pmo,
      Storage,
      Keyword.put(storage, :endpoint, "https://s3.example.test/proxy")
    )

    on_exit(fn -> Application.put_env(:rinto_pmo, Storage, storage) end)

    {_, token} = seed_grant(insert(:multica_agent), [@prepare_grant])
    error = tool_error(call(base, token, @prepare, %{content_type: "application/pdf"}))

    assert error =~ "503 (storage_unavailable)"
    assert error =~ "reason: unsupported_capability"
    assert error =~ "capability: copy_with_endpoint_prefix"
    assert Repo.aggregate(Upload, :count) == 0
  end

  test "upload success is serialized if the domain supplies a POST grant (test adapter only)",
       %{base: base} do
    previous = Application.fetch_env(:rinto_pmo, :attachment_direct_upload)
    Application.put_env(:rinto_pmo, :attachment_direct_upload, DirectUploadFixture)

    on_exit(fn ->
      case previous do
        {:ok, adapter} -> Application.put_env(:rinto_pmo, :attachment_direct_upload, adapter)
        :error -> Application.delete_env(:rinto_pmo, :attachment_direct_upload)
      end
    end)

    agent = insert(:multica_agent)
    {_, token} = seed_grant(agent, [@prepare_grant])

    response = call(base, token, @prepare, %{content_type: "application/pdf", filename: "report"})
    assert %{headers: %{"cache-control" => ["no-store"]}} = response
    assert_prepared(value(response), agent.id)
  end

  test "public attachment requests map invalid, missing, pending and signing errors", %{
    base: base
  } do
    actor = insert(:multica_agent)
    {_, token} = seed_grant(actor, [@prepare_grant, @download_grant])
    assert names(mcp(base, token, "tools/list")) == [@download, @prepare]

    assert %{body: %{"error" => %{"code" => -32_602}}} =
             call(base, token, @prepare, %{filename: "missing-content-type"})

    assert %{body: %{"error" => %{"code" => -32_602}}} =
             call(base, token, @download, %{uri: 123})

    validation = tool_error(call(base, token, @prepare, %{content_type: "invalid MIME"}))
    assert validation =~ "422 (validation_error)"
    assert validation =~ "content_type:"
    assert Repo.aggregate(Upload, :count) == 0

    assert tool_error(call(base, token, @download, %{uri: "https://example.test/file"})) =~
             "400 (bad_request)"

    upload =
      Repo.insert!(%Upload{
        id: UUIDv7.generate(),
        actor_id: actor.id,
        content_type: "text/plain",
        bind_expires_at: DateTime.add(DateTime.utc_now(), 600)
      })

    pending = "rinto://attachment/#{upload.id}"

    for uri <- [pending, "rinto://attachment/#{UUIDv7.generate()}"] do
      assert tool_error(call(base, token, @download, %{uri: uri})) =~ "404 (not_found)"
    end

    attachment = insert(:attachment)
    storage = Application.fetch_env!(:rinto_pmo, Storage)
    Application.put_env(:rinto_pmo, Storage, Keyword.put(storage, :access_key_id, nil))
    on_exit(fn -> Application.put_env(:rinto_pmo, Storage, storage) end)

    assert tool_error(call(base, token, @download, %{uri: "rinto://attachment/#{attachment.id}"})) =~
             "500 (attachment_unreadable)"

    assert Repo.aggregate(Upload, :count) == 1
  end

  if is_nil(@s3_endpoint) do
    @tag skip: "requires an explicitly configured disposable S3 server"
  end

  test "MCP PUT over the old limit binds through the real document save and survives replay",
       %{base: base} do
    configure_disposable_bucket()
    actor = insert(:multica_agent)
    {_, token} = seed_grant(actor, [@prepare_grant, @download_grant])

    args = %{content_type: "application/octet-stream", filename: "artifact.bin"}

    assert %{"res_key" => key, "uri" => uri, "upload" => grant} =
             value(call(base, token, @prepare, args))

    assert %{"method" => "PUT", "url" => url, "headers" => headers} = grant
    assert headers["if-none-match"] == "*"
    assert headers["content-type"] == "application/octet-stream"
    assert URI.parse(url).path =~ "/attachment-uploads/#{key}"

    on_exit(fn ->
      assert :ok = Storage.delete_upload(key)
      assert :ok = Storage.delete(key)
    end)

    wrong_type = Map.put(headers, "content-type", "text/plain")
    assert Req.put!(url, headers: wrong_type, body: "wrong MIME", retry: false).status == 403

    payload = :binary.copy("x", @image_limit + 1)
    assert Req.put!(url, headers: headers, body: payload, retry: false).status in 200..299

    assert tool_error(call(base, token, @download, %{uri: uri})) =~ "404 (not_found)"
    assert %Upload{actor_id: actor_id} = Repo.get!(Upload, Key.id(key))
    assert actor_id == actor.id

    expect(RintoPMO.DocumentsMock, :create_document, &Documents.create_document/1)

    assert %{status: 201} =
             web(base, :post, "/api/v1/documents", %{
               title: "MCP attachment integration",
               markdown: "[Artifact](#{uri})"
             })

    refute Repo.get(Upload, Key.id(key))
    assert Repo.get!(Attachment, Key.id(key)).byte_size == byte_size(payload)

    assert %{"url" => download, "expires_in" => 300} =
             value(call(base, token, @download, %{uri: uri}))

    assert URI.parse(download).path =~ "/attachments/#{key}"
    assert %{status: 200, body: ^payload} = Req.get!(download, retry: false)

    replay = :binary.copy("y", byte_size(payload))
    assert %{status: 412} = Req.put!(url, headers: headers, body: replay, retry: false)
    assert %{status: 200, body: ^payload} = Req.get!(download, retry: false)

    # Even if staging was removed while the grant was live, it cannot target
    # the permanent object. This also checks the staging/final prefix split.
    assert :ok = Storage.delete_upload(key)
    assert Req.put!(url, headers: headers, body: replay, retry: false).status in 200..299
    assert %{status: 200, body: ^payload} = Req.get!(download, retry: false)

    assert %{"res_key" => orphan, "uri" => orphan_uri, "upload" => orphan_grant} =
             value(call(base, token, @prepare, args))

    assert Req.put!(orphan_grant["url"],
             headers: orphan_grant["headers"],
             body: "unbound",
             retry: false
           ).status in 200..299

    on_exit(fn -> assert :ok = Storage.delete_upload(orphan) end)
    assert {:ok, _} = Storage.inspect_upload(orphan)
    assert :ok = Attachments.cleanup_expired(Repo.get!(Upload, Key.id(orphan)).bind_expires_at)
    refute Repo.get(Upload, Key.id(orphan))
    assert {:error, :enoent} = Storage.inspect_upload(orphan)
    assert tool_error(call(base, token, @download, %{uri: orphan_uri})) =~ "404 (not_found)"
    assert %{status: 200, body: ^payload} = Req.get!(download, retry: false)
  end

  test "MCP responses are not published as endpoint telemetry; other API responses are", %{
    base: base
  } do
    agent = insert(:multica_agent)
    {_id, token} = seed_grant(agent, ["tool:attachment_download_url"])
    listener = self()

    # The endpoint skips Plug.Telemetry for /mcp so a signed URL in a response
    # body never reaches event metadata. Listen for what does get published.
    :telemetry.attach(
      "credential-http-endpoint-telemetry",
      [:phoenix, :endpoint, :stop],
      fn _event, _measurements, metadata, _config ->
        send(listener, {:endpoint_stop, metadata.conn.request_path})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("credential-http-endpoint-telemetry") end)

    assert names(mcp(base, token, "tools/list")) == [@download]

    attachment = insert(:attachment)
    response = call(base, token, @download, %{uri: "rinto://attachment/#{attachment.id}"})
    assert %{"url" => _signed_url, "expires_in" => 300} = value(response)

    # Telemetry fires before the adapter sends the response, so the silence
    # is already complete once the client has the answer.
    refute_received {:endpoint_stop, _path}

    # Control: the same listener does see a request that goes through the plug.
    assert %{status: 200} = web(base, :get, "/api/v1/actors/me")
    assert_received {:endpoint_stop, "/api/v1/actors/me"}
  end

  test "the legacy authenticated multipart upload path is no longer routed", %{base: base} do
    assert %{status: 404} =
             Req.post!(base <> "/api/v1/attachments",
               headers: bearer(Actors.configured_token()),
               form_multipart: [
                 file: {ImageFixtures.png(), filename: "upload.png", content_type: "image/png"}
               ],
               retry: false
             )
  end

  test "the larger MCP envelope limit applies only to MCP JSON", %{base: base} do
    too_big = :binary.copy("x", 8_000_001)

    assert %{status: 413} =
             Req.post!(base <> "/api/v1/chat/attachments/uploads",
               headers: bearer(Actors.configured_token()),
               json: %{oversize: too_big},
               retry: false
             )

    # Use the real parser with a raw body but no socket: a server can close a
    # streaming client before that client has sent the final multipart boundary.
    body =
      Enum.join(
        [
          "--boundary",
          ~s(Content-Disposition: form-data; name="file"; filename="image.png"),
          "",
          too_big,
          "--boundary--",
          ""
        ],
        "\r\n"
      )

    for path <- ["/api/v1/requirements", "/mcp"] do
      assert_error_sent 413, fn ->
        build_conn()
        |> put_req_header("content-type", "multipart/form-data; boundary=boundary")
        |> post(path, body)
      end
    end
  end

  test "MCP-saved Sketchbook designs reach the web reader and the previous draft remains readable",
       %{
         base: base,
         current_actor: human
       } do
    keys = ~w(workset_create workset_document_create workset_document_update)

    {_id, token} = seed_grant(human, Enum.map(keys, &"tool:#{&1}"))

    %{"id" => book} = value(call(base, token, "draft_book-create", %{title: "Prototype review"}))

    original = """
    # Workspace

    ```html title="A · Checklist"
    <button onclick="this.textContent = 'Done'">Review copy</button>
    ```

    ```html title="B · Board"
    <div>To do</div><div>Done</div>
    ```
    """

    assert %{"id" => doc, "version" => 1} =
             value(
               call(base, token, "draft_book-document_create", %{
                 draft_book_id: book,
                 title: "Today's workspace",
                 markdown: original
               })
             )

    ids = %{draft_book_id: book, document_id: doc}
    path = "/api/v1/worksets/#{book}/documents/#{doc}"

    assert %{status: 200, body: %{"data" => %{"version" => 1, "markdown" => ^original}}} =
             web(base, :get, path)

    edited = String.replace(original, "Review copy", "Review text")
    update = Map.merge(ids, %{base_version: 1, markdown: edited})
    assert %{"version" => 2} = value(call(base, token, "draft_book-document_update", update))

    assert %{body: %{"result" => %{"isError" => true, "content" => [%{"text" => error}]}}} =
             call(base, token, "draft_book-document_update", %{update | markdown: "stale write"})

    assert error =~ "stale_review_document"

    assert %{status: 200, body: %{"data" => %{"version" => 2, "markdown" => ^edited}}} =
             web(base, :get, "/api/v1/worksets/#{book}/documents/#{doc}")

    assert %{status: 200, body: %{"data" => [%{"version" => 2}, %{"version" => 1, "id" => rev}]}} =
             web(base, :get, path <> "/revisions")

    assert %{status: 200, body: %{"data" => %{"version" => 1, "markdown" => ^original}}} =
             web(base, :get, path <> "/revisions/#{rev}")
  end

  test "management is human-only, strict, one-time, and private in storage and app logs", %{
    base: base,
    current_actor: human
  } do
    agent = insert(:multica_agent)
    archived = insert(:multica_agent, enabled: false, archived_at: DateTime.utc_now())
    historical = insert(:actor)
    payload = %{"actor_id" => agent.id, "capability_keys" => []}

    assert %{status: 200, body: catalog} = web(base, :get, @management <> "/catalog")

    assert MapSet.new(catalog["actors"]) ==
             MapSet.new([
               %{"id" => human.id, "name" => human.name, "kind" => "human"},
               %{"id" => agent.id, "name" => agent.name, "kind" => "agent"}
             ])

    refute Map.has_key?(catalog, "agents")

    assert %{
             "tools" => tools,
             "resources" => [],
             "resource_templates" => templates,
             "prompts" => [
               %{"name" => @estimate_prompt, "key" => @prompt_grant, "kind" => "prompt"},
               %{
                 "name" => "skill-prepare",
                 "key" => "prompt:prepare_skill",
                 "kind" => "prompt"
               }
             ]
           } = catalog

    expected_grants =
      [{@prepare, @prepare_grant}, {@download, @download_grant}] ++
        Enum.map(
          @draft_book_names ++
            @draft_book_version_names ++ @requirement_body_names ++ @case_names,
          &{&1, "tool:#{&1}"}
        ) ++
        @requirement_grants ++
        Enum.map(@published_names -- [@download, @prepare], &{&1, "tool:#{&1}"})

    assert Enum.map(tools, &{&1["name"], &1["key"]}) ==
             Enum.sort_by(expected_grants, &elem(&1, 1))

    assert Enum.all?(tools, &(&1["aliases"] == []))
    assert Enum.map(templates, & &1["key"]) == Enum.map(@resource_types, &resource_grant/1)

    for bad_keys <- [
          ["tool:*"],
          ["tool:review_list"],
          ["tool:unknown"],
          ["tool:attachment_upload"],
          ["tool:attachment-get_download_url"],
          ["tool:attachment"],
          ["tool:reference-resolve"],
          ["tool:link-convert", "tool:reference-resolve"],
          ["tool:reference_resolve"],
          ["tool:reference_read"],
          [@download_grant, @download_grant],
          ["tool:fact_list"],
          ["tool:fact-*"],
          ["tool:fact-list", "tool:fact-list"],
          ["tool:workset_list"],
          ["tool:workset_show"],
          ["tool:requirement-list"],
          ["tool:requirement_show"],
          ["tool:workset_list", "tool:workset_list"],
          ["tool:workset_list", "tool:unknown"]
        ] do
      assert %{status: 422, body: %{"error" => "invalid_capability_keys"}} =
               web(base, :post, @management, %{payload | "capability_keys" => bad_keys})
    end

    for invalid_id <- [archived.id, historical.id, UUIDv7.generate()] do
      assert %{status: 422, body: %{"error" => "ineligible_actor"}} =
               web(base, :post, @management, %{payload | "actor_id" => invalid_id})
    end

    assert %{status: 422, body: %{"error" => "invalid_mcp_token_request"}} =
             web(base, :post, @management, Map.put(payload, "token", "not accepted"))

    assert Repo.aggregate(Credential, :count) == 0

    log =
      capture_log([level: :debug], fn ->
        assert %{
                 status: 201,
                 headers: %{"cache-control" => ["no-store"]},
                 body: %{"credential" => %{"id" => id}, "token" => token}
               } =
                 web(base, :post, @management, payload)

        send(self(), {:issued, id, token})

        assert %{status: 401} = web(base, :get, @management <> "/catalog", nil, token)
        assert %{status: 401} = web(base, :get, @management, nil, token)
        assert %{status: 401} = web(base, :post, @management, payload, token)
        assert %{status: 401} = web(base, :delete, @management <> "/" <> id, nil, token)
        assert %{status: 401} = web(base, :get, "/api/v1/actors/me", nil, token)
        assert %{status: 200} = web(base, :get, "/api/v1/actors/me")
        assert %{status: 401} = web(base, :get, "/api/v1/%6dcp-tokens", nil, nil)
        assert names(mcp(base, token, "tools/list")) == []
      end)

    assert_received {:issued, id, token}
    refute String.contains?(log, token)
    refute String.contains?(log, Actors.configured_token())
    assert Repo.aggregate(Credential, :count) == 1

    assert %Credential{digest: digest, issued_by_id: issuer, revoked_at: nil} =
             Repo.get!(Credential, id)

    assert issuer == human.id
    assert digest == :crypto.hash(:sha256, token)

    assert %{
             status: 200,
             headers: %{"cache-control" => ["no-store"]},
             body: %{"tokens" => [listed]}
           } = web(base, :get, @management)

    assert Map.keys(listed) |> Enum.sort() ==
             ~w(actor baseline capability_keys grant_revision id issued_at retired_capability_keys revoked_at status unknown_capability_keys write_block)

    assert listed["status"] == "active"
    assert %{status: 204} = web(base, :delete, @management <> "/" <> id)
    assert %{status: 404} = web(base, :delete, @management <> "/" <> id)

    assert %Credential{digest: nil, revoked_by_id: ^issuer, revoked_at: %DateTime{}} =
             Repo.get!(Credential, id)

    assert %{body: %{"tokens" => [%{"status" => "revoked"}]}} = web(base, :get, @management)
  end

  test "the web Bearer alone enables management; missing or invalid Bearer cannot write", %{
    base: base,
    current_actor: human
  } do
    assert %{status: 200} = web(base, :get, @management <> "/catalog")
    payload = %{actor_id: human.id, capability_keys: []}

    assert %{status: 201, body: %{"credential" => %{"id" => id}}} =
             web(base, :post, @management, payload)

    revoke_path = @management <> "/" <> id

    for bearer <- [nil, "not-the-web-credential"] do
      assert %{status: 401, headers: %{"www-authenticate" => ["Bearer"]}} =
               web(base, :get, @management, nil, bearer)

      assert %{status: 401} = web(base, :post, @management, payload, bearer)
      assert %{status: 401} = web(base, :delete, revoke_path, nil, bearer)
    end

    assert %{status: 401} =
             Req.get!(base <> @management <> "/catalog",
               headers: [{"x-forwarded-for", "127.0.0.1"}],
               retry: false
             )

    assert Repo.aggregate(Credential, :count) == 1
    assert %Credential{revoked_at: nil} = Repo.get!(Credential, id)
    assert %{status: 204} = web(base, :delete, revoke_path)
  end

  test "replaces one active credential's permissions for its next MCP request", %{base: base} do
    agent = insert(:multica_agent)
    initial_keys = ["tool:label-list"]

    assert %{status: 201, body: %{"credential" => issued, "token" => token}} =
             web(base, :post, @management, %{actor_id: agent.id, capability_keys: initial_keys})

    id = issued["id"]
    path = @management <> "/" <> id
    original = Repo.get!(Credential, id)
    {other_id, other_token} = seed_grant(agent, initial_keys)
    sibling = Repo.get!(Credential, other_id)

    create_args = %{action: "create", name: "topic", options: [%{value: "scope update"}]}
    unavailable = rejection(call(base, token, "unregistered_tool"))
    assert value(call(base, token, "label-list")) == %{}
    assert rejection(call(base, token, "property-write", create_args)) == unavailable

    keys = ["tool:property-list", "tool:property-write"]
    expected = %{issued | "capability_keys" => keys, "grant_revision" => "2"}

    assert %{
             status: 200,
             headers: %{"cache-control" => ["no-store"]},
             body: body
           } = web(base, :patch, path, %{capability_keys: Enum.reverse(keys)})

    assert %{"credential" => updated} = body
    refute updated["baseline"] == issued["baseline"]
    assert updated == %{expected | "baseline" => updated["baseline"]}
    assert Repo.get!(Credential, id) == %{original | capability_keys: keys, grant_revision: 2}
    assert Repo.get!(Credential, other_id) == sibling

    assert %{"property" => %{"options" => [%{"id" => label_id}]}} =
             value(call(base, token, "property-write", create_args))

    assert rejection(call(base, token, "label-list")) == unavailable

    assert value(call(base, other_token, "label-list", %{k: "topic", v: "scope update"})) ==
             %{"topic" => %{"scope update" => label_id}}

    assert rejection(call(base, other_token, "property-write", create_args)) == unavailable

    assert %{status: 200, body: cleared} = web(base, :patch, path, %{capability_keys: []})

    assert %{"credential" => %{"capability_keys" => [], "grant_revision" => "3", "id" => ^id}} =
             cleared

    assert names(mcp(base, token, "tools/list")) == []
    assert rejection(call(base, token, "property-write", create_args)) == unavailable
    assert names(mcp(base, other_token, "tools/list")) == ["label-list"]

    assert %{status: 200, body: %{"tokens" => tokens}} = web(base, :get, @management)
    assert Enum.find(tokens, &(&1["id"] == id)) == cleared["credential"]
  end

  test "permission edits refuse non-managers, invalid input and inactive credentials", %{
    base: base
  } do
    agent = insert(:multica_agent)
    {id, token} = seed_grant(agent, ["tool:label-list"])
    path = @management <> "/" <> id
    original = Repo.get!(Credential, id)
    payload = %{capability_keys: []}

    for bearer <- [nil, "invalid-web-bearer", token] do
      assert %{status: 401, headers: %{"www-authenticate" => ["Bearer"]}} =
               web(base, :patch, path, payload, bearer)
    end

    for invalid <- [
          %{},
          %{actor_id: agent.id, capability_keys: []},
          Map.put(payload, :token, "no")
        ] do
      assert %{status: 422, body: %{"error" => "invalid_mcp_token_update_request"}} =
               web(base, :patch, path, invalid)
    end

    assert %{status: 422, body: %{"error" => "invalid_mcp_token_update_request"}} =
             web(base, :patch, path <> "?capability_keys[]=tool:label-create", %{})

    assert %{status: 422, body: %{"error" => "invalid_mcp_token_update_request"}} =
             Req.patch!(base <> path,
               headers: bearer(Actors.configured_token()),
               form: [{"capability_keys[]", "tool:label-create"}],
               retry: false
             )

    for bad_keys <- [
          nil,
          "tool:label-list",
          [1],
          ["tool:unknown"],
          ["tool:*"],
          ["tool:label-list", "tool:label-list"],
          ["tool:label-list", "tool:fact_list"]
        ] do
      assert %{status: 422, body: %{"error" => "invalid_capability_keys"}} =
               web(base, :patch, path, %{capability_keys: bad_keys})
    end

    assert Repo.get!(Credential, id) == original

    for missing <- ["invalid-id", UUIDv7.generate()] do
      assert %{status: 404, body: %{"error" => "not_found"}} =
               web(base, :patch, @management <> "/" <> missing, payload)
    end

    archived =
      agent
      |> Ecto.Changeset.change(enabled: false, archived_at: DateTime.utc_now())
      |> Repo.update!()

    assert %{status: 404, body: %{"error" => "not_found"}} = web(base, :patch, path, payload)
    assert Repo.get!(Credential, id) == original

    archived |> Ecto.Changeset.change(enabled: true, archived_at: nil) |> Repo.update!()
    assert %{status: 204} = web(base, :delete, path)
    revoked = Repo.get!(Credential, id)
    assert %{status: 404, body: %{"error" => "not_found"}} = web(base, :patch, path, payload)
    assert Repo.get!(Credential, id) == revoked
    assert %{status: 401} = mcp(base, token, "tools/list")
  end

  test "a stored task grant does not reach a retired state-changing handler", %{base: base} do
    holder = insert(:multica_agent)
    task = insert(:task, assignee_id: holder.id)
    {_, token} = seed_grant(holder, ["tool:task_start"])

    assert rejection(call(base, token, "task_start", %{"task_id" => task.id})) ==
             rejection(call(base, token, "unregistered_tool"))

    assert Repo.get!(PMOTask, task.id).status == :open
  end

  test "current document grants and templates cannot read dedicated storage", ctx do
    stub_with(RintoPMO.DocumentsMock, Documents)
    stub_with(RintoPMO.SearchMock, RintoPMO.Search)

    d =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    r = Repo.insert!(%DocumentRevision{document_id: d.id, creator_id: ctx.current_actor.id})

    b =
      Repo.insert!(%DocumentBlock{
        revision_id: r.id,
        role: :title,
        position: 0,
        content: "Private fixture",
        block_id: UUIDv7.generate(),
        actor_id: ctx.current_actor.id
      })

    a =
      Repo.insert!(%Annotation{
        document_id: d.id,
        revision_id: r.id,
        content: "Private note",
        actor_id: ctx.current_actor.id
      })

    p =
      Repo.insert!(%ChangeSnapshot{
        document_id: d.id,
        base_revision_id: r.id,
        actor_id: ctx.current_actor.id,
        computed_at: DateTime.utc_now(),
        change: %{"after" => "Private proposal"}
      })

    holder = insert(:multica_agent)

    tool_set =
      ~w(document-show document-get_content document-list_revisions document-get_annotation document-get_proposal document-search)

    resource_set = [
      {"document", d.id},
      {"block", b.block_id},
      {"annotation", a.id},
      {"proposal", p.id}
    ]

    keys =
      Enum.map(tool_set, &("tool:" <> &1)) ++
        Enum.map(resource_set, fn {type, _} -> resource_grant(type) end)

    {_, token} = seed_grant(holder, keys)
    assert names(mcp(ctx.base, token, "tools/list")) == Enum.sort(tool_set)

    input = %{"document_id" => d.id}

    for {tool, args} <- [
          {"document-show", input},
          {"document-get_content", Map.put(input, "revision_id", r.id)},
          {"document-list_revisions", input},
          {"document-get_annotation", Map.put(input, "annotation_id", a.id)},
          {"document-get_proposal", Map.put(input, "proposal_id", p.id)}
        ] do
      assert tool_error(call(ctx.base, token, tool, args)) =~ "404 (not_found)"
    end

    assert %{"data" => [], "index_status" => "ready"} =
             value(
               call(ctx.base, token, "document-search", %{"q" => "Private", "type" => "document"})
             )

    for {type, id} <- resource_set do
      assert resource_error(ctx.base, token, "rinto://#{type}/#{id}") ==
               {-31_000, "Resource unavailable"}
    end
  end

  test "r8.3 category and revision grants are separate from creation and template grants", ctx do
    holder = insert(:multica_agent)
    {:ok, category} = Categories.create(%{"name" => "Operations"})

    {:ok, document} =
      NativeDocuments.create(ctx.current_actor, %{
        "scope" => "native",
        "title" => "New document",
        "markdown" => "Revision content"
      })

    {_, reader} =
      seed_grant(holder, ["tool:document-list_categories", "tool:document-list_revisions"])

    {_, creator} = seed_grant(holder, ["tool:document-create"])
    {_, writer} = seed_grant(holder, ["tool:document-set_category"])
    {_, searcher} = seed_grant(holder, ["tool:document-search"])

    assert names(mcp(ctx.base, reader, "tools/list")) ==
             ~w(document-list_categories document-list_revisions)

    assert names(mcp(ctx.base, writer, "tools/list")) == ["document-set_category"]
    assert names(mcp(ctx.base, searcher, "tools/list")) == ["document-search"]

    assert tool_error(
             call(ctx.base, searcher, "document-search", %{
               "scope" => "native",
               "q" => "Revision",
               "type" => "block"
             })
           ) =~ "403 (forbidden)"

    input = %{
      "document_id" => document.id,
      "scope" => "native",
      "scope_binding_id" => document.scope_binding_id,
      "category_id" => category.id
    }

    assert %{"categories" => [%{"id" => id}]} =
             value(call(ctx.base, reader, "document-list_categories"))

    assert id == category.id

    assert %{"revisions" => [%{"id" => revision_id, "title" => "New document"}]} =
             value(
               call(ctx.base, reader, "document-list_revisions", Map.take(input, ["document_id"]))
             )

    assert revision_id == document.latest_revision.id

    assert rejection(call(ctx.base, reader, "document-set_category", input)) ==
             rejection(call(ctx.base, reader, "unregistered_tool"))

    assert tool_error(
             call(ctx.base, creator, "document-create", %{
               "title" => "No category permission",
               "body" => "Content",
               "scope" => "native",
               "category_id" => category.id
             })
           ) =~ "403 (forbidden)"

    assert %{"category_id" => ^id} = value(call(ctx.base, writer, "document-set_category", input))
    assert Documents.get_document!(document.id).latest_revision.id == revision_id
  end

  test "document-show reports the D2 head title and original/latest authors; D2 selections require a quote",
       ctx do
    writer = insert(:multica_agent)
    creator = ctx.current_actor.id
    last_author = writer.id
    stub_with(RintoPMO.DocumentsMock, Documents)
    stub_with(RintoPMO.AnnotationsMock, RintoPMO.Annotations)
    stub_with(RintoPMO.LinksMock, RintoPMO.Links)

    {:ok, doc} =
      NativeDocuments.create(ctx.current_actor, %{
        "scope" => "native",
        "title" => "First title",
        "markdown" => "甲🙂甲🙂"
      })

    first_id = doc.latest_revision.id
    block = List.last(doc.latest_revision.blocks).block_id
    id = doc.id

    {_, token} =
      seed_grant(
        writer,
        ~w(tool:document-show tool:document-update_content tool:document-create_annotation)
      )

    args = %{
      "document_id" => id,
      "scope" => "native",
      "scope_binding_id" => doc.scope_binding_id,
      "base_revision_id" => first_id,
      "expected_mode" => "direct",
      "intent" => "publish_now",
      "title" => "Latest title"
    }

    assert %{"current_revision_id" => head} =
             value(call(ctx.base, token, "document-update_content", args))

    assert %{
             "title" => "Latest title",
             "creator_id" => ^creator,
             "last_updated_by_id" => ^last_author,
             "current_revision_id" => ^head,
             "revisions" => [%{"title" => "Latest title"}, %{"title" => "First title"}]
           } =
             value(call(ctx.base, token, "document-show", %{"document_id" => id}))

    note = %{
      "document_id" => id,
      "revision_id" => first_id,
      "block_id" => block,
      "body" => "Exact segment"
    }

    range = %{"start" => 7, "end" => 14}

    for selection <- [range, Map.put(range, "quote", "wrong")] do
      assert tool_error(
               call(
                 ctx.base,
                 token,
                 "document-create_annotation",
                 Map.put(note, "selection", selection)
               )
             ) =~ "validation_error"
    end

    accepted = Map.put(note, "selection", Map.put(range, "quote", "甲🙂"))

    assert %{status: 200, body: response} =
             call(ctx.base, token, "document-create_annotation", accepted)

    assert %{"result" => result} = rpc_body(response)
    refute result["isError"]

    assert %RintoPMO.Annotations.Annotation{selected_text: "甲🙂", selection: ^range} =
             Repo.one!(RintoPMO.Annotations.Annotation)
  end

  test "public MCP exposes only explicit document grants and dispatches draft/formal updates",
       ctx do
    holder = insert(:multica_agent)
    reader = insert(:multica_agent)
    requirement = insert(:requirement)

    revision =
      insert(:document_revision,
        document:
          build(:document,
            requirement_id: requirement.id,
            status: :draft,
            kind: :general,
            locked: nil
          )
      )

    insert(:document_block, revision: revision, role: :title, position: 0, content: "Initial")
    id = revision.document_id
    base = ctx.base

    stub_with(RintoPMO.DocumentsMock, Documents)
    keys = ["tool:document-get_content", "tool:document-show", "tool:document-update_content"]
    assert {:ok, _, token} = RintoPMOWeb.MCPHelpers.issue(ctx.current_actor, holder.id, keys)
    {_, read_token} = seed_grant(reader, ["tool:document-get_content", "tool:doc_propose"])

    assert names(mcp(base, token, "tools/list")) ==
             ~w(document-get_content document-show document-update_content)

    assert names(mcp(base, read_token, "tools/list")) == ["document-get_content"]

    args = %{
      "document_id" => id,
      "base_revision_id" => revision.id,
      "title" => "Draft revision",
      "scope" => "requirement",
      "scope_binding_id" => revision.document.scope_binding_id,
      "expected_requirement_id" => requirement.id
    }

    unavailable = rejection(call(base, read_token, "unregistered_tool"))
    assert rejection(call(base, read_token, "document-update_content", args)) == unavailable
    assert rejection(call(base, read_token, "doc_propose", args)) == unavailable

    assert %{"outcome" => "published", "revision" => %{"id" => head, "title" => "Draft revision"}} =
             value(call(base, token, "document-update_content", args))

    assert %{"revision_id" => ^head, "title" => "Draft revision"} =
             value(call(base, read_token, "document-get_content", %{"document_id" => id}))

    assert {:ok, _} = Documents.formalize_document(Documents.get_document!(id))

    edit =
      Map.merge(args, %{
        "base_revision_id" => head,
        "title" => "Candidate",
        "intent" => "proposal_only",
        "expected_mode" => "manual",
        "working_copy_id" => nil,
        "working_copy_version" => 0
      })

    assert %{body: %{"error" => %{"code" => -32_602}}} =
             call(base, token, "document-update_content", Map.put(edit, "actor_id", reader.id))

    assert Repo.aggregate(WorkingCopy, :count) == 0

    assert %{
             "outcome" => "working_copy_saved",
             "working_copy" => %{"version" => 1, "actor_id" => author}
           } =
             value(call(base, token, "document-update_content", edit))

    assert author == holder.id

    assert tool_error(
             call(base, read_token, "document-get_content", %{
               "document_id" => id,
               "working_copy" => true
             })
           ) =~ "403 (forbidden)"

    assert %{"working_copies" => [%{"title" => "Candidate", "actor_id" => ^author}]} =
             value(
               call(base, token, "document-get_content", %{
                 "document_id" => id,
                 "working_copy" => true,
                 "actor_id" => "me"
               })
             )

    assert %{"title" => "Draft revision", "working_copies" => [%{"actor_id" => ^author}]} =
             value(call(base, token, "document-show", %{"document_id" => id}))

    {_, resource_token} = seed_grant(reader, [resource_grant("document")])
    canonical = "rinto://document/#{id}"

    for uri <- [canonical, @release_origin <> "/documents/#{id}"] do
      assert %{
               "id" => ^id,
               "revision_id" => ^head,
               "title" => "Draft revision",
               "labels_status" => "not_applicable",
               "markdown" => ""
             } = resource_value(base, resource_token, uri, canonical)
    end

    assert Repo.get!(DocumentRevision, head).is_latest
    assert Repo.aggregate(from(r in DocumentRevision, where: r.document_id == ^id), :count) == 2

    assert rejection(call(base, token, "document-commit", args)) ==
             rejection(call(base, token, "unregistered_tool"))

    assert %{status: 401} =
             web(base, :post, "/api/v1/documents/#{id}/commit", %{proposal_ids: []}, token)
  end

  @tag :fixture
  test "human and agent grants preserve their attribution and can be revoked independently", %{
    base: base,
    current_actor: human
  } do
    agent = insert(:multica_agent)
    revision = insert(:document_revision)
    {agent_id, agent_token} = seed_grant(agent, ["tool:document-reply_annotation"])
    {human_id, human_token} = seed_grant(human, ["tool:document-create_annotation"])

    assert names(mcp(base, human_token, "tools/list")) == ["document-create_annotation"]
    assert names(mcp(base, agent_token, "tools/list")) == ["document-reply_annotation"]

    note = %{
      "document_id" => revision.document_id,
      "revision_id" => revision.id,
      "body" => "Human note"
    }

    unavailable = rejection(call(base, human_token, "unregistered_tool"))
    assert rejection(call(base, agent_token, "document-create_annotation", note)) == unavailable
    assert Repo.aggregate(Annotation, :count) == 0

    expect(RintoPMO.DocumentsMock, :get_document!, 2, &Documents.get_document!/1)
    expect(RintoPMO.AnnotationsMock, :create_annotation, &Annotations.create_annotation/2)
    expect(RintoPMO.AnnotationsMock, :get_annotation!, &Annotations.get_annotation!/2)
    expect(RintoPMO.AnnotationsMock, :create_reply, &Annotations.create_reply/2)

    assert %{status: 200, body: %{"result" => %{"content" => [%{"text" => annotation_report}]}}} =
             call(base, human_token, "document-create_annotation", note)

    annotation = Repo.one!(Annotation)
    assert annotation_report =~ annotation.id
    assert annotation.actor_id == human.id

    reply = %{
      "document_id" => revision.document_id,
      "annotation_id" => annotation.id,
      "body" => "Agent reply"
    }

    assert rejection(call(base, human_token, "document-reply_annotation", reply)) == unavailable
    assert Repo.aggregate(AnnotationReply, :count) == 0

    assert %{status: 200, body: %{"result" => %{"content" => [%{"text" => reply_report}]}}} =
             call(base, agent_token, "document-reply_annotation", reply)

    persisted_reply = Repo.one!(AnnotationReply)
    assert reply_report =~ persisted_reply.id
    assert persisted_reply.actor_id == agent.id

    assert %{status: 401} = web(base, :get, @management <> "/catalog", nil, human_token)
    assert %{status: 401} = web(base, :get, @management, nil, human_token)

    assert %{status: 401} =
             web(
               base,
               :post,
               @management,
               %{actor_id: human.id, capability_keys: []},
               human_token
             )

    assert %{status: 401} = web(base, :delete, @management <> "/" <> agent_id, nil, human_token)
    assert %{status: 401} = web(base, :get, "/api/v1/actors/me", nil, human_token)
    assert Repo.aggregate(Credential, :count) == 2

    assert %{body: %{"tokens" => listed}} = web(base, :get, @management)

    assert Map.new(listed, &{&1["id"], {&1["actor"]["id"], &1["status"]}}) ==
             %{agent_id => {agent.id, "active"}, human_id => {human.id, "active"}}

    assert %{status: 204} = web(base, :delete, @management <> "/" <> human_id)
    assert %{status: 401} = mcp(base, human_token, "tools/list")
    assert names(mcp(base, agent_token, "tools/list")) == ["document-reply_annotation"]
    assert %{body: %{"tokens" => listed}} = web(base, :get, @management)

    assert Map.new(listed, &{&1["id"], &1["status"]}) == %{
             agent_id => "active",
             human_id => "revoked"
           }
  end

  test "disabling the human actor makes it unavailable for new and existing MCP credentials", %{
    base: base,
    current_actor: human
  } do
    {id, token} = seed_grant(human, ["tool:task_list"])
    assert names(mcp(base, token, "tools/list")) == []
    human |> Ecto.Changeset.change(enabled: false) |> Repo.update!()

    assert %{status: 401} = mcp(base, token, "tools/list")
    assert %{body: %{"actors" => []}} = web(base, :get, @management <> "/catalog")

    assert %{body: %{"tokens" => [%{"id" => ^id, "status" => "actor_unavailable"}]}} =
             web(base, :get, @management)

    assert %{status: 422, body: %{"error" => "ineligible_actor"}} =
             web(base, :post, @management, %{actor_id: human.id, capability_keys: []})

    assert Repo.aggregate(Credential, :count) == 1
  end

  test "empty, stale, ambiguous and old shared credentials receive no handshake", %{base: base} do
    agent = insert(:multica_agent)
    {_id, token} = seed_grant(agent, ["tool:task_list"])

    for invalid <- [nil, "invalid", Actors.configured_token(), "#{token}, #{token}"] do
      assert %{status: 401, headers: %{"www-authenticate" => [_]}} =
               mcp(base, invalid, "server/discover")
    end

    assert %{status: 401} =
             mcp(base, token, "server/discover", %{},
               extra_headers: [{"authorization", "Bearer #{token}"}]
             )

    agent
    |> Ecto.Changeset.change(enabled: false, archived_at: DateTime.utc_now())
    |> Repo.update!()

    assert %{status: 401} = mcp(base, token, "server/discover")

    assert %{body: %{"tokens" => [%{"status" => "actor_unavailable"}]}} =
             web(base, :get, @management)
  end

  defp configure_disposable_bucket do
    storage = [
      endpoint: @s3_endpoint,
      download_endpoint: System.get_env("ATTACHMENT_TEST_S3_DOWNLOAD_ENDPOINT", @s3_endpoint),
      bucket: System.fetch_env!("ATTACHMENT_TEST_S3_BUCKET"),
      access_key_id: System.fetch_env!("ATTACHMENT_TEST_S3_ACCESS_KEY"),
      secret_access_key: System.fetch_env!("ATTACHMENT_TEST_S3_SECRET_KEY"),
      region: System.get_env("ATTACHMENT_TEST_S3_REGION", "us-east-1")
    ]

    original = Application.fetch_env!(:rinto_pmo, Storage)
    req_opts = Application.fetch_env!(:ex_aws, :req_opts)
    Application.put_env(:rinto_pmo, Storage, storage)
    Application.delete_env(:ex_aws, :req_opts)

    on_exit(fn ->
      Application.put_env(:rinto_pmo, Storage, original)
      Application.put_env(:ex_aws, :req_opts, req_opts)
    end)
  end

  defp resource_fixtures(human) do
    requirement =
      insert(:requirement,
        description: String.duplicate("Full description. ", 70),
        estimate_optimistic: 30,
        estimate_likely: 60,
        estimate_pessimistic: 90,
        estimate_difficulty: 3,
        estimate_complexity: 2
      )

    issue = UUIDv7.generate()
    assert {:ok, _} = Requirements.bind_requirement_issue(requirement.id, issue, "test-workspace")
    assert {:ok, tracking} = Tracking.summary(requirement.id)
    assert {:ok, loaded_req} = Requirements.read_requirement(requirement.id)

    requirement_detail =
      loaded_req
      |> Map.take(
        ~w(id parent_id title description priority status status_sequence archived_at content_source body_revision_id)a
      )
      |> Map.merge(%{
        blocks: loaded_req.body_blocks,
        tracking: tracking,
        labels: [],
        multica_issues: [%{issue_id: issue, url: nil}]
      })

    assert {:ok, book} = Reviews.create_review(%{title: "Book", description: "Directory only"})

    assert {:ok, draft} =
             RintoPMO.LegacyDraftFixture.create(book.id, %{
               title: "Draft",
               markdown: "Do not return this"
             })

    assert {:ok, draft} =
             Reviews.DraftBook.update(
               {:web, human.id, RintoPMO.Actors.actor_token_generation()},
               book.id,
               draft.id,
               %{
                 "title" => "New draft",
                 "markdown" => "Private draft body",
                 "base_version" => draft.version
               }
             )

    assert {:ok, _} =
             WorksetPrototypes.create(book.id, %{
               "title" => "Prototype",
               "entry_path" => "index.html",
               "files" => [
                 %{"path" => "index.html", "content_base64" => Base.encode64("<p>Private</p>")}
               ]
             })

    book_detail =
      Map.take(book, ~w(id title description status archived_at meta)a)
      |> Map.put(:documents, [Map.take(draft, [:id, :title, :version])])

    doc = insert(:document)
    original = insert(:document_revision, document: doc)

    insert(:document_block,
      revision: original,
      actor: human,
      role: :title,
      position: 0,
      content: "Original"
    )

    document = doc.id
    # Mirror Documents.next_revision_id/1: same-millisecond random UUIDs can
    # otherwise sort the current fixture before its parent.
    next_id = UUIDv7.generate(UUIDv7.timestamp(original.id) + 1)
    current = insert_revision_after(original, id: next_id, document: doc)

    title_block =
      insert(:document_block,
        revision: current,
        actor: human,
        role: :title,
        position: 0,
        content: "Published"
      )

    block =
      insert(:document_block,
        revision: current,
        actor: human,
        role: :body,
        content: "First block\n\n",
        position: 1
      )

    second_block =
      insert(:document_block,
        revision: current,
        actor: human,
        role: :body,
        content: "Second block",
        position: 2
      )

    note =
      insert(:annotation,
        document: doc,
        revision: current,
        actor: human,
        block_id: block.block_id,
        selected_text: "First"
      )

    insert(:annotation_reply, annotation: note, content: "Reply only")
    insert(:annotation, document: doc, content: "Other thread")

    note_detail =
      AnnotationJSON.show(%{annotation: Repo.preload(note, :replies)}).data

    proposal =
      insert(:change_snapshot, document: doc, base_revision: current, actor: human)

    insert(:change_snapshot, document: doc, base_revision: current)

    [
      {"requirement", requirement.id, "/requirements/#{requirement.id}", requirement_detail},
      {"draft_book", book.id, "/draft-books/#{book.id}", book_detail},
      {"document", document, "/documents/#{document}",
       %{
         id: document,
         document_id: document,
         title: "Published",
         revision_id: current.id,
         current_revision_id: current.id,
         parent_id: original.id,
         scope: "native",
         scope_binding_id: doc.scope_binding_id,
         content_format: "blocks_v2",
         category_id: nil,
         creator_id: human.id,
         locked: false,
         publish_mode: "direct",
         labels: [],
         markdown: "First block\n\nSecond block",
         blocks:
           Enum.map([title_block, block, second_block], fn b ->
             %{
               block_id: b.block_id,
               position: b.position,
               role: Atom.to_string(b.role),
               content: b.content,
               actor_id: b.actor_id
             }
           end)
       }},
      {"block", block.block_id, "/documents/#{document}?block=#{block.block_id}",
       %{
         id: block.block_id,
         document_id: document,
         revision_id: current.id,
         content: block.content
       }},
      {"annotation", note.id, "/documents/#{document}?annotation=#{note.id}", note_detail},
      {"proposal", proposal.id, "/documents/#{document}/proposals/#{proposal.id}",
       ChangeSnapshot.view(proposal)}
    ]
    |> Enum.map(fn {type, id, page, detail} ->
      {type, id, ["/r/#{type}/#{id}", page], detail |> JSON.encode!() |> JSON.decode!()}
    end)
  end

  defp pending_resource_revision(context, audit, id, base, statement) do
    assert {:ok, %{"revision_id" => pending}} =
             LegacyKnowledgeFixture.propose(
               context,
               %{
                 id: id,
                 base_revision_id: base,
                 statement: statement,
                 request_id: UUIDv7.generate()
               },
               audit
             )

    pending
  end

  defp confirm_resource_revision(context, audit, id, base, statement) do
    revision = pending_resource_revision(context, audit, id, base, statement)

    assert {:ok, _} =
             context.confirm(
               %{id: id, revision_id: revision, expected_current_revision_id: base},
               audit
             )

    revision
  end

  defp issue_tool(base, agent, name) do
    assert %{status: 201, body: %{"token" => token}} =
             web(base, :post, @management, %{
               actor_id: agent.id,
               capability_keys: ["tool:" <> name]
             })

    token
  end

  defp knowledge_views(type) when type in ~w(fact habit),
    do: for(history? <- [false, true], full? <- [false, true], do: {history?, full?})

  defp knowledge_views("skill"), do: [{false, false}, {true, false}]

  defp knowledge_uris(type, id, history?, full? \\ false) do
    page =
      case type do
        "fact" -> "/facts?fact=#{id}"
        "habit" -> "/habits/#{id}"
        "skill" -> "/skills/#{id}"
      end

    for uri <- ["rinto://#{type}/#{id}", @release_origin <> page] do
      uri = if full?, do: uri_selection(uri, "view=full"), else: uri
      if history?, do: uri_selection(uri, "include_revisions=true"), else: uri
    end
  end

  defp uri_selection(uri, selector) do
    separator = if String.contains?(uri, "?"), do: "&", else: "?"
    uri <> separator <> selector
  end

  defp resource_template(type), do: "rinto://#{type}/{id}"
  defp resource_grant(type), do: "resource_template:" <> resource_template(type)

  defp discovered_templates(base, token) do
    assert %{status: 200, body: %{"result" => %{"resourceTemplates" => templates}}} =
             mcp(base, token, "resources/templates/list")

    Enum.map(templates, & &1["uriTemplate"])
  end

  defp legacy_session(base, token) do
    params = %{
      "protocolVersion" => @legacy,
      "capabilities" => %{},
      "clientInfo" => %{"name" => "rinto-test", "version" => "1"}
    }

    assert %{status: 200, headers: %{"mcp-session-id" => [session]}} =
             mcp(base, token, "initialize", params, version: @legacy)

    opts = [version: @legacy, session: session]

    assert %{status: 202} =
             mcp(base, token, "notifications/initialized", %{}, opts ++ [notification: true])

    opts
  end

  defp resource_session(base, token) do
    params = %{
      "protocolVersion" => @legacy,
      "capabilities" => %{},
      "clientInfo" => %{"name" => "resources-test", "version" => "1"}
    }

    assert %{
             status: 200,
             headers: %{"mcp-session-id" => [session]},
             body: %{"result" => %{"capabilities" => %{"resources" => _}}}
           } =
             mcp(base, token, "initialize", params, version: @legacy)

    opts = [version: @legacy, session: session]

    assert %{status: 202} =
             mcp(base, token, "notifications/initialized", %{}, opts ++ [notification: true])

    opts
  end

  defp resource_read(base, token, uri, opts),
    do: mcp(base, token, "resources/read", %{"uri" => uri}, opts)

  defp resource_value(base, token, uri, canonical, opts \\ []) do
    assert %{status: 200, body: body} = resource_read(base, token, uri, opts)

    assert %{
             "result" => %{
               "contents" => [
                 %{"uri" => ^canonical, "mimeType" => "application/json", "text" => json}
               ]
             }
           } = rpc_body(body)

    JSON.decode!(json)
  end

  defp resource_error(base, token, uri, opts \\ []) do
    assert %{body: body} = resource_read(base, token, uri, opts)
    assert %{"error" => %{"code" => code, "message" => message}} = rpc_body(body)
    {code, message}
  end

  # Seed historical grant records directly: the real management API no longer
  # issues those keys. The HTTP tests still exercise DB-backed authentication.
  defp seed_grant(actor, keys) do
    assert {:ok, credential, token} =
             RintoPMOWeb.MCPHelpers.issue(Actors.get_owner(), actor.id, keys)

    {credential.id, token}
  end

  describe "conditional grant management" do
    setup do
      old = Application.fetch_env!(:rinto_pmo, :mcp_grant_policy)
      on_exit(fn -> Application.put_env(:rinto_pmo, :mcp_grant_policy, old) end)
      %{agent: insert(:multica_agent)}
    end

    test "rejects writes from previous r8.5 and r8.6 catalogs without widening existing grants",
         %{
           base: base,
           agent: agent
         } do
      isolate()
      keys = ~w(tool:document-show tool:draft_book-get_revision)
      {id, token} = seed_grant(agent, keys)
      path = @management <> "/" <> id
      original = Repo.get!(Credential, id)
      {catalog, row} = snapshot(base, id)
      assert catalog["mapping_version"] == "r8.7"
      assert catalog["completion_enabled"]
      assert row["capability_keys"] == keys
      assert names(mcp(base, token, "tools/list")) == ["document-show", "draft_book-get_revision"]

      # Stale catalog_version digests from prior r8.4/r8.5/r8.6 schemas must be rejected
      # with 409 catalog_changed on issue/replace/complete while retaining revoke (DELETE).
      previous_versions = [
        "c61af8741c6efd16549d79d9bb55d17ff2b6462cf621506baec97df9125e2008",
        "36fbc382666e4de84859af204aebe71d0a11fc22457e86b99a616134e242fc28",
        Base.encode16(:crypto.hash(:sha256, "r8.5-stale-catalog"), case: :lower),
        Base.encode16(:crypto.hash(:sha256, "r8.6-stale-catalog"), case: :lower)
      ]

      for version <- previous_versions do
        stale = %{catalog | "catalog_version" => version}

        assert %{status: 409, body: %{"error" => "catalog_changed"}} =
                 web(base, :post, @management, %{
                   actor_id: agent.id,
                   capability_keys: keys,
                   catalog_version: version
                 })

        assert %{status: 409, body: %{"error" => "catalog_changed"}} =
                 web(base, :patch, path, edit(stale, row, keys ++ ["tool:case-show"]))

        completion =
          Grants.complete(
            keys,
            Enum.map(catalog["cells"], fn cell ->
              %{capability_keys: cell["capability_keys"]}
            end)
          )

        assert %{status: 409, body: %{"error" => "catalog_changed"}} =
                 web(base, :patch, path, edit(stale, row, completion, "complete"))
      end

      assert Repo.get!(Credential, id) == original
      assert snapshot(base, id) == {catalog, row}
      assert names(mcp(base, token, "tools/list")) == ["document-show", "draft_book-get_revision"]
      assert %{status: 204} = web(base, :delete, path)
      assert %{status: 401} = mcp(base, token, "tools/list")
    end

    test "protects retired history and completes only the occupied cells of one credential", %{
      base: base,
      agent: agent
    } do
      current = ~w(tool:document-show tool:requirement_update)

      history =
        ~w(tool:document-list_label_candidates tool:document-list_labels tool:reference-resolve)

      {id, token} = seed_grant(agent, current ++ history)
      {other, _} = seed_grant(agent, ["tool:document-bind_label"])
      path = @management <> "/" <> id
      original = Repo.get!(Credential, id)
      sibling = Repo.get!(Credential, other)

      # In compatibility mode, neither resending nor omitting history is safe.
      assert %{status: 422} = replace_grants(base, id, current ++ history)

      assert %{status: 409, body: %{"error" => "grant_blocked"}} =
               replace_grants(base, id, current)

      {compat, old} = snapshot(base, id)
      assert compat["completion_enabled"] == false

      assert %{status: 409, body: %{"error" => "completion_disabled"}} =
               web(base, :patch, path, edit(compat, old, [], "complete"))

      isolate()
      {catalog, row} = snapshot(base, id)
      assert catalog["completion_enabled"]
      assert catalog["mapping_version"] == "r8.7"
      assert length(catalog["cells"]) == 50
      assert row["capability_keys"] == current
      assert row["retired_capability_keys"] == history
      assert row["grant_revision"] == "1"
      assert is_nil(row["write_block"])

      assert %{status: 409, body: %{"error" => "catalog_changed"}} =
               web(base, :patch, path, edit(compat, old, []))

      assert %{status: 409} = replace_grants(base, other, [])

      target =
        Enum.sort(cell(catalog, "document", "read") ++ cell(catalog, "requirement", "write"))

      assert length(target -- current) == 9
      refute @convert_grant in target
      payload = edit(catalog, row, target, "complete")

      for invalid <- [
            current,
            target -- ["tool:requirement_create"],
            target ++ ["tool:document-bind_label"],
            target ++ [@convert_grant],
            target -- current
          ] do
        assert %{status: 422, body: %{"error" => "invalid_completion"}} =
                 web(base, :patch, path, %{payload | capability_keys: invalid})
      end

      assert %{status: 422, body: %{"error" => "invalid_capability_keys"}} =
               web(base, :patch, path, %{payload | capability_keys: target ++ history})

      assert %{status: 422, body: %{"error" => "invalid_capability_keys"}} =
               web(base, :patch, path, %{
                 payload
                 | capability_keys: [@convert_grant, @retired_resolve_grant]
               })

      assert Repo.get!(Credential, id) == original

      assert %{status: 200, body: %{"credential" => changed}} = web(base, :patch, path, payload)
      assert {^catalog, ^changed} = snapshot(base, id)
      assert changed["grant_revision"] == "2"
      assert changed["capability_keys"] == target
      assert changed["retired_capability_keys"] == history
      assert Repo.get!(Credential, id).digest == original.digest
      assert Repo.get!(Credential, other) == sibling
      assert "requirement-create" in names(mcp(base, token, "tools/list"))
      refute @convert in names(mcp(base, token, "tools/list"))

      assert %{status: 409, body: %{"error" => "grant_conflict"}} =
               web(base, :patch, path, payload)

      # Explicit grant and removal of tool:link-convert preserves retired history and updates runtime auth.
      with_convert = Enum.sort([@convert_grant | target])

      assert %{status: 200, body: %{"credential" => granted}} =
               web(base, :patch, path, edit(catalog, changed, with_convert))

      assert granted["grant_revision"] == "3"
      assert granted["retired_capability_keys"] == history
      assert @convert in names(mcp(base, token, "tools/list"))

      # Unchanged save does not increment grant_revision or add an audit row.
      assert %{status: 200, body: %{"credential" => ^granted}} =
               web(base, :patch, path, edit(catalog, granted, with_convert))

      assert %{status: 200} = web(base, :patch, path, edit(catalog, granted, []))
      {_, cleared} = snapshot(base, id)
      assert cleared["capability_keys"] == []
      assert cleared["retired_capability_keys"] == history
      assert cleared["status"] == "active"
      assert names(mcp(base, token, "tools/list")) == []
      assert Repo.get!(Credential, id).capability_keys == history

      assert [
               %{grant_revision: 2, intent: "complete"},
               %{grant_revision: 3, intent: "replace"},
               %{grant_revision: 4, intent: "replace"}
             ] =
               Repo.all(
                 from(c in RintoPMO.MCPCredentials.GrantChange,
                   where: c.credential_id == ^id,
                   order_by: c.grant_revision
                 )
               )
    end

    test "retired candidate keys cannot be discovered, dispatched, or added to grants",
         %{base: base, agent: agent} do
      isolate()
      retired = ~w(tool:fact-list_candidates tool:habit-list_candidates)
      current = "tool:fact-list"

      for active <- [[], [current]] do
        {id, token} = seed_grant(agent, retired ++ active)
        {catalog, row} = snapshot(base, id)
        assert row["status"] == "active"
        assert row["capability_keys"] == active
        assert row["retired_capability_keys"] == retired
        assert row["unknown_capability_keys"] == []

        assert names(mcp(base, token, "tools/list")) ==
                 Enum.map(active, &String.replace_prefix(&1, "tool:", ""))

        unavailable = rejection(call(base, token, "unregistered_tool"))

        for "tool:" <> name <- retired do
          assert rejection(call(base, token, name, %{})) == unavailable
        end

        assert %{status: 422, body: %{"error" => "invalid_capability_keys"}} =
                 web(
                   base,
                   :patch,
                   @management <> "/" <> id,
                   edit(catalog, row, retired ++ active)
                 )
      end
    end

    test "handles retired-only reference-resolve credentials and suspend/restore generation transitions",
         %{base: base, agent: agent} do
      isolate()

      # R-only credential stays active, editable, with empty usable grants and cannot call old or new tool.
      {r_only_id, r_only_token} = seed_grant(agent, [@retired_resolve_grant])
      {catalog, r_row} = snapshot(base, r_only_id)
      assert r_row["status"] == "active"
      assert r_row["capability_keys"] == []
      assert r_row["retired_capability_keys"] == [@retired_resolve_grant]
      assert r_row["unknown_capability_keys"] == []
      assert is_nil(r_row["write_block"])
      assert names(mcp(base, r_only_token, "tools/list")) == []

      unavailable = rejection(call(base, r_only_token, "unregistered_tool"))
      assert rejection(call(base, r_only_token, @convert, %{"input" => ""})) == unavailable

      assert rejection(call(base, r_only_token, "reference-resolve", %{"input" => ""})) ==
               unavailable

      # Granting N on R-only preserves R; revoking N returns to R-only.
      r_path = @management <> "/" <> r_only_id

      assert %{status: 200, body: %{"credential" => with_n}} =
               web(base, :patch, r_path, edit(catalog, r_row, [@convert_grant]))

      assert with_n["capability_keys"] == [@convert_grant]
      assert with_n["retired_capability_keys"] == [@retired_resolve_grant]
      assert names(mcp(base, r_only_token, "tools/list")) == [@convert]

      # Emergency suspension: withdraw only tool:link-convert with a new generation.
      {keep_id, keep_token} = seed_grant(agent, [@convert_grant])
      {revoke_id, _} = seed_grant(agent, [@convert_grant])
      human = Repo.get_by!(Actor, source: :human)

      gen1 = catalog_for([], "gen-1")
      assert gen1.valid
      assert length(gen1.metadata.cells) == 50
      keep_row_1 = Grants.project(Repo.get!(Credential, keep_id), gen1)
      assert keep_row_1.capability_keys == [@convert_grant]
      assert is_nil(keep_row_1.write_block)

      # Suspend: withdraw tool:link-convert + new generation gen-2.
      gen2 = catalog_for([@convert_grant], "gen-2")
      assert gen2.valid
      assert length(gen2.metadata.cells) == 49
      refute Enum.any?(gen2.metadata.cells, &(&1.resource == "reference"))
      refute gen2.metadata.catalog_version == gen1.metadata.catalog_version

      suspended_base = release_fixture([@convert_grant])
      assert names(mcp(suspended_base, keep_token, "tools/list")) == []
      susp_unavailable = rejection(call(suspended_base, keep_token, "unregistered_tool"))

      assert rejection(call(suspended_base, keep_token, @convert, %{"input" => ""})) ==
               susp_unavailable

      assert rejection(call(suspended_base, keep_token, "reference-resolve", %{"input" => ""})) ==
               susp_unavailable

      keep_cred_2 = Repo.get!(Credential, keep_id)
      assert keep_cred_2.capability_keys == [@convert_grant]
      keep_row_2 = Grants.project(keep_cred_2, gen2)
      assert keep_row_2.capability_keys == []
      assert keep_row_2.unknown_capability_keys == [@convert_grant]
      assert keep_row_2.write_block == "unknown_key"

      blocked_req = %{
        intent: "replace",
        legacy: false,
        actor_id: agent.id,
        capability_keys: [],
        catalog_version: gen2.metadata.catalog_version,
        grant_revision: keep_row_2.grant_revision,
        baseline: keep_row_2.baseline
      }

      assert {:error, :grant_blocked} =
               MCPCredentials.replace_capabilities(human, keep_id, blocked_req, gen2)

      # Independent revocation still succeeds while suspended.
      assert :ok = MCPCredentials.revoke(human, revoke_id)

      # Restore: re-publish tool:link-convert with a distinct generation gen-3.
      gen3 = catalog_for([], "gen-3")
      assert gen3.valid
      assert length(gen3.metadata.cells) == 50
      refute gen3.metadata.catalog_version == gen1.metadata.catalog_version
      refute gen3.metadata.catalog_version == gen2.metadata.catalog_version

      stale_gen1_req = %{
        intent: "replace",
        legacy: false,
        actor_id: agent.id,
        capability_keys: [],
        catalog_version: gen1.metadata.catalog_version,
        grant_revision: keep_row_1.grant_revision,
        baseline: keep_row_1.baseline
      }

      assert {:error, :catalog_changed} =
               MCPCredentials.replace_capabilities(human, keep_id, stale_gen1_req, gen3)

      keep_row_3 = Grants.project(Repo.get!(Credential, keep_id), gen3)
      assert keep_row_3.capability_keys == [@convert_grant]
      assert keep_row_3.unknown_capability_keys == []
      assert is_nil(keep_row_3.write_block)
    end

    test "compares revision even after ABA, and never treats route errors as target rejection", %{
      base: base,
      agent: agent
    } do
      isolate()
      catalog = web(base, :get, @management <> "/catalog").body

      create = %{
        actor_id: agent.id,
        capability_keys: [],
        catalog_version: catalog["catalog_version"]
      }

      assert %{status: 409} = web(base, :post, @management, %{create | catalog_version: "stale"})

      assert %{status: 201, body: %{"credential" => first}} =
               web(base, :post, @management, create)

      id = first["id"]
      path = @management <> "/" <> id
      update = edit(catalog, first, ["tool:document-show"])
      assert %{status: 409} = web(base, :patch, path, %{update | actor_id: UUIDv7.generate()})
      assert %{status: 409} = web(base, :patch, path, %{update | baseline: "stale"})
      assert %{status: 422} = web(base, :patch, path, Map.delete(update, :baseline))
      assert %{status: 422} = web(base, :patch, path, Map.put(update, :extra, true))
      assert %{status: 422} = web(base, :patch, @management <> "/invalid", update)
      assert %{status: 200, body: %{"credential" => second}} = web(base, :patch, path, update)

      assert %{status: 200, body: %{"credential" => third}} =
               web(base, :patch, path, edit(catalog, second, []))

      assert third["grant_revision"] == "3"

      assert %{status: 200, body: %{"credential" => ^third}} =
               web(base, :patch, path, edit(catalog, third, []))

      assert %{status: 409, body: %{"error" => "grant_conflict"}} =
               web(base, :patch, path, update)

      assert %{status: 204} = web(base, :delete, path)

      assert %{status: 409, body: %{"error" => "catalog_changed"}} =
               web(base, :patch, path, %{update | catalog_version: "stale"})

      for url <- [path, @management <> "/" <> UUIDv7.generate()] do
        assert %{status: 409, body: %{"error" => "grant_target_unavailable", "details" => %{}}} =
                 web(base, :patch, url, update)
      end

      assert %{status: 404, body: %{"error" => "not_found"}} = web(base, :delete, path)
      assert %{status: 404} = web(base, :patch, path <> "/missing", update)
    end

    test "separates unknown, duplicate and restricted rows and fails closed without a roster", %{
      base: base,
      agent: agent
    } do
      {held, _} = seed_grant(agent, ["tool:workset_list"])

      {duplicate, _} =
        seed_grant(agent, ~w(tool:workset_list tool:draft_book-list tool:workset_show))

      {unknown, _} = seed_grant(agent, ~w(tool:label-cleanup tool:document-show))
      {personal, _} = seed_grant(Actors.get_owner(), ["tool:document-bind_label"])
      isolate([held])

      for {id, reason} <- [
            {held, "restricted"},
            {duplicate, "duplicate_key"},
            {unknown, "unknown_key"}
          ] do
        {catalog, row} = snapshot(base, id)
        assert row["write_block"] == reason

        assert %{status: 409, body: %{"error" => "grant_blocked"}} =
                 web(base, :patch, @management <> "/" <> id, edit(catalog, row, []))
      end

      {catalog, row} = snapshot(base, personal)
      request = edit(catalog, row, cell(catalog, "document", "bind"), "complete")

      assert %{status: 422, body: %{"error" => "invalid_completion"}} =
               web(base, :patch, @management <> "/" <> personal, request)

      for invalid <- [nil, "invalid", "[1]", ~s(["bad"])] do
        Application.put_env(:rinto_pmo, :mcp_grant_policy,
          mode: "isolated",
          generation: "test",
          restricted: invalid
        )

        {locked, row} = snapshot(base, personal)
        refute locked["completion_enabled"]
        assert row["write_block"] == "restricted"

        assert %{status: 409} =
                 web(base, :patch, @management <> "/" <> personal, edit(locked, row, []))
      end
    end

    for has_block <- [false, true] do
      test "checks fresh grants within negotiated session families (block: #{has_block})", %{
        base: base,
        agent: agent
      } do
        isolate()
        stub_with(RintoPMO.DocumentsMock, Documents)
        revision = insert(:document_revision)
        id = revision.document_id

        block =
          insert(:document_block,
            revision: revision,
            actor: Actors.get_owner(),
            content: "Published"
          )

        uri = "rinto://document/#{id}"
        block_uri = "rinto://block/#{block.block_id}"

        keys =
          ["tool:document-show"] ++
            if(unquote(has_block), do: [resource_grant("block")], else: [])

        {credential, token} = seed_grant(agent, keys)

        opts =
          if unquote(has_block),
            do: resource_session(base, token),
            else: legacy_session(base, token)

        {catalog, row} = snapshot(base, credential)
        path = @management <> "/" <> credential
        assert names(mcp(base, token, "tools/list", %{}, opts)) == ["document-show"]

        assert %{"labels" => []} =
                 value(
                   mcp(
                     base,
                     token,
                     "tools/call",
                     %{name: "document-show", arguments: %{document_id: id}},
                     opts
                   )
                 )

        if unquote(has_block) do
          assert resource_error(base, token, uri, opts) == {-32_002, "Resource unavailable"}
          refute Map.has_key?(resource_value(base, token, block_uri, block_uri, opts), "labels")
        end

        target = cell(catalog, "document", "read")
        assert length(target -- keys) == if(unquote(has_block), do: 7, else: 8)

        assert %{status: 200, body: %{"credential" => changed}} =
                 web(base, :patch, path, edit(catalog, row, target, "complete"))

        assert "document-get_content" in names(mcp(base, token, "tools/list", %{}, opts))
        assert {:ok, %{id: label}} = RintoPMO.PropertyFixture.label("area", "Live")
        assert {:ok, _} = Labels.bind(:document, id, {:id, label})

        assert %{"labels" => [%{"id" => ^label}]} =
                 value(
                   mcp(
                     base,
                     token,
                     "tools/call",
                     %{name: "document-show", arguments: %{document_id: id}},
                     opts
                   )
                 )

        if unquote(has_block) do
          assert %{"labels" => [%{"id" => ^label}]} = resource_value(base, token, uri, uri, opts)
        else
          assert {_, -32_601} = rejection(resource_read(base, token, uri, opts))

          assert %{"labels" => [%{"id" => ^label}]} =
                   resource_value(base, token, uri, uri, resource_session(base, token))
        end

        assert %{"labels" => [%{"id" => ^label}]} = resource_value(base, token, uri, uri)
        assert {^catalog, ^changed} = snapshot(base, credential)
        assert %{status: 200} = web(base, :patch, path, edit(catalog, changed, []))
        assert [] = names(mcp(base, token, "tools/list", %{}, opts))

        if unquote(has_block),
          do: assert(resource_error(base, token, uri, opts) == {-32_002, "Resource unavailable"})

        assert %{status: 204} = web(base, :delete, path)
        assert %{status: 401} = mcp(base, token, "ping", %{}, opts)
      end
    end
  end

  defp catalog_for(unpublished, generation) do
    Application.put_env(:rinto_pmo, :mcp_grant_policy,
      mode: "isolated",
      generation: generation,
      restricted: "[]"
    )

    [unpublished: unpublished]
    |> ResourceReleaseFixtureServer.server()
    |> Capabilities.catalog()
    |> Map.values()
    |> List.flatten()
    |> Grants.catalog()
  end

  defp mcp_trace_loop(log) do
    receive do
      {:trace, _, _, _} = event ->
        Agent.update(log, &[event | &1])
        mcp_trace_loop(log)

      {:flush, owner, token} ->
        ref = :erlang.trace_delivered(:all)
        drain_mcp_trace(log, ref)
        send(owner, {:flushed, token})
        mcp_trace_loop(log)

      :stop ->
        :ok
    end
  end

  defp drain_mcp_trace(log, ref) do
    receive do
      {:trace, _, _, _} = event ->
        Agent.update(log, &[event | &1])
        drain_mcp_trace(log, ref)

      {:trace_delivered, _, ^ref} ->
        :ok
    end
  end

  defp flush_all_traces(collector) do
    token = make_ref()
    send(collector, {:flush, self(), token})
    assert_receive {:flushed, ^token}, 2_000
  end

  defp isolate(ids \\ []) do
    Application.put_env(:rinto_pmo, :mcp_grant_policy,
      mode: "isolated",
      generation: "test-cut",
      restricted: JSON.encode!(ids)
    )
  end

  defp snapshot(base, id) do
    %{status: 200, body: catalog} = web(base, :get, @management <> "/catalog")

    %{status: 200, body: %{"complete" => true, "catalog_version" => version, "tokens" => rows}} =
      web(base, :get, @management)

    assert version == catalog["catalog_version"]
    {catalog, Enum.find(rows, &(&1["id"] == id))}
  end

  defp cell(catalog, resource, operation) do
    Enum.find(catalog["cells"], &(&1["resource"] == resource and &1["operation"] == operation))[
      "capability_keys"
    ]
  end

  defp edit(catalog, row, keys, intent \\ "replace") do
    %{
      intent: intent,
      actor_id: row["actor"]["id"],
      capability_keys: keys,
      catalog_version: catalog["catalog_version"],
      baseline: row["baseline"],
      grant_revision: row["grant_revision"]
    }
  end

  defp web(base, method, path, body \\ nil, token \\ Actors.configured_token()) do
    options = [url: base <> path, method: method, headers: bearer(token), retry: false]
    Req.request!(if body, do: Keyword.put(options, :json, body), else: options)
  end

  defp bearer(nil), do: []
  defp bearer(token), do: [{"authorization", "Bearer #{token}"}]

  defp mcp(base, token, method, params \\ %{}, opts \\ []) do
    version = Keyword.get(opts, :version, @modern)
    headers = [{"accept", "application/json, text/event-stream"} | bearer(token)]
    envelope = %{"jsonrpc" => "2.0", "method" => method, "params" => params}

    envelope =
      if opts[:notification],
        do: envelope,
        else: Map.put(envelope, "id", System.unique_integer([:positive]))

    {headers, envelope} = protocol(headers, envelope, version)
    headers = if opts[:session], do: [{"mcp-session-id", opts[:session]} | headers], else: headers

    Req.post!(base <> Keyword.get(opts, :path, "/mcp"),
      json: envelope,
      headers: headers ++ Keyword.get(opts, :extra_headers, []),
      redirect: false,
      retry: false
    )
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

  defp call(base, token, name, args \\ %{}),
    do: mcp(base, token, "tools/call", %{"name" => name, "arguments" => args})

  defp names(%{status: 200, body: body}) do
    assert %{"result" => %{"tools" => tools}} = rpc_body(body)
    Enum.sort(Enum.map(tools, & &1["name"]))
  end

  defp rpc_body(body) when is_binary(body) do
    assert ["data: " <> json] =
             Enum.filter(String.split(body, "\n"), &String.starts_with?(&1, "data: {"))

    JSON.decode!(json)
  end

  defp rpc_body(body) when is_map(body), do: body

  defp value(%{status: 200, body: body}) do
    assert %{"result" => %{"content" => [%{"text" => text}]}} = rpc_body(body)
    JSON.decode!(text)
  end

  defp assert_prepared(result, actor_id) do
    assert %{
             "res_key" => res_key,
             "uri" => uri,
             "upload" => %{
               "method" => "POST",
               "url" => "https://fixture.example.test/",
               "fields" => %{
                 "key" => staging_key,
                 "Content-Type" => "application/pdf"
               }
             },
             "upload_expires_at" => upload_deadline,
             "bind_expires_at" => bind_deadline
           } = result

    id = Key.id(res_key)
    assert res_key == id <> ".pdf"
    assert uri == "rinto://attachment/#{res_key}"
    assert staging_key == "attachment-uploads/#{res_key}"
    assert {:ok, upload_expires_at, 0} = DateTime.from_iso8601(upload_deadline)
    assert {:ok, bind_expires_at, 0} = DateTime.from_iso8601(bind_deadline)
    assert DateTime.before?(upload_expires_at, bind_expires_at)

    assert %Upload{
             actor_id: ^actor_id,
             content_type: "application/pdf",
             filename: "report",
             bind_expires_at: ^bind_expires_at
           } = Repo.get!(Upload, id)

    refute Repo.get(Attachment, id)
  end

  defp tool_error(response) do
    assert %{
             status: 200,
             body: %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}
           } =
             response

    text
  end

  defp assert_no_business_capabilities(handshake) do
    refute Map.has_key?(handshake, "instructions")

    for family <- ~w(tools prompts resources completions) do
      refute Map.has_key?(handshake["capabilities"], family)
    end
  end

  defp rejection(%{status: status, body: body}) do
    assert %{"error" => %{"code" => code}} = rpc_body(body)
    {status, code}
  end
end
