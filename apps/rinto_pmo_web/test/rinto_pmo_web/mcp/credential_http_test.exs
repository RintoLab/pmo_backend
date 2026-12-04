defmodule RintoPMOWeb.MCP.CredentialHTTPTest do
  use RintoPMOWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias RintoPMO.{
    Actors,
    Annotations,
    Attachments,
    AttachmentsMock,
    Documents,
    ImageFixtures,
    Projects,
    Repo,
    Tasks
  }

  alias RintoPMO.Annotations.{Annotation, AnnotationReply}
  alias RintoPMO.Attachments.Storage
  alias RintoPMO.Documents.{BlockProposal, DocumentRevision}
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMO.Reviews.Review
  alias RintoPMO.Tasks.Task
  alias RintoPMOWeb.MCP.{ReviewTools, Toolsets}

  @management "/api/v1/mcp-tokens"
  @modern "2026-07-28"
  @legacy "2025-11-25"
  @image_limit 20_000_000

  setup :set_mox_global

  setup do
    listener =
      start_supervised!(
        {Bandit, plug: @endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
    {:ok, base: "http://localhost:#{port}"}
  end

  test "retired and unknown MCP subpaths return 404 even with a valid token", %{base: base} do
    agent = insert(:multica_agent)
    {_id, token} = issue(base, agent, ["tool:project_list"])

    for path <- ~w(/mcp/all /mcp/architect /mcp/pm /mcp/dev /mcp/unknown) do
      assert %{status: 404} = mcp(base, token, "tools/list", %{}, path: path)
    end
  end

  test "two credentials on one URL have independent discovery and dispatch; revoke invalidates the original session",
       %{base: base} do
    a = insert(:multica_agent)
    b = insert(:multica_agent)
    projects = [insert(:project), insert(:project)]
    expect(RintoPMO.ProjectsMock, :list_projects, fn -> Projects.list_projects() end)

    {a_id, a_token} = issue(base, a, ["tool:project_list"])
    {_b_id, b_token} = issue(base, b, ["tool:workset_list"])
    {_other_id, other_token} = issue(base, a, ["tool:workset_list"])
    {_empty_id, empty_token} = issue(base, a, [])

    assert names(mcp(base, a_token, "tools/list")) == ["project_list"]
    assert names(mcp(base, b_token, "tools/list")) == ["review_list", "workset_list"]
    assert names(mcp(base, other_token, "tools/list")) == ["review_list", "workset_list"]
    assert names(mcp(base, empty_token, "tools/list")) == []

    assert %{status: 200, body: %{"result" => discovery}} = mcp(base, a_token, "server/discover")
    refute Map.has_key?(discovery["capabilities"], "resources")
    assert discovery["instructions"] =~ "Your credential decides"

    assert %{"projects" => found} = value(call(base, a_token, "project_list"))
    assert Enum.sort(Enum.map(found, & &1["id"])) == Enum.sort(Enum.map(projects, & &1.id))
    assert %{"worksets" => rows} = value(call(base, b_token, "workset_list"))
    assert %{"reviews" => ^rows} = value(call(base, b_token, "review_list"))

    unavailable = rejection(call(base, a_token, "unregistered_tool"))
    assert rejection(call(base, a_token, "workset_list")) == unavailable
    assert rejection(call(base, a_token, "review_list")) == unavailable
    assert rejection(call(base, b_token, "project_list")) == unavailable
    assert rejection(call(base, a_token, "mcp_token_issue")) == unavailable

    writes = Repo.aggregate(Review, :count)

    assert rejection(call(base, a_token, "review_create", %{"title" => "Not created"})) ==
             unavailable

    assert Repo.aggregate(Review, :count) == writes

    assert %{status: 200, headers: %{"mcp-session-id" => [session]}} =
             mcp(
               base,
               a_token,
               "initialize",
               %{
                 "protocolVersion" => @legacy,
                 "capabilities" => %{},
                 "clientInfo" => %{"name" => "rinto-test", "version" => "1"}
               },
               version: @legacy
             )

    assert %{status: 202} =
             mcp(base, a_token, "notifications/initialized", %{},
               version: @legacy,
               session: session,
               notification: true
             )

    assert names(mcp(base, a_token, "tools/list", %{}, version: @legacy, session: session)) == [
             "project_list"
           ]

    refute mcp(base, other_token, "tools/list", %{}, version: @legacy, session: session).status ==
             200

    assert %{status: 204} = web(base, :delete, @management <> "/" <> a_id)

    assert %{status: 401, headers: %{"www-authenticate" => [_]}} =
             mcp(base, a_token, "tools/list", %{}, version: @legacy, session: session)

    assert %{status: 401} = mcp(base, a_token, "server/discover")
    assert names(mcp(base, other_token, "tools/list")) == ["review_list", "workset_list"]
  end

  test "attachment capabilities are independent, and the signed response is not cacheable", %{
    base: base
  } do
    agent = insert(:multica_agent)
    attachment = insert(:attachment)
    uri = "rinto://attachment/#{attachment.id}"

    {_upload_id, upload} = issue(base, agent, ["tool:attachment_upload"])
    {download_id, download} = issue(base, agent, ["tool:attachment_download_url"])

    assert names(mcp(base, upload, "tools/list")) == ["attachment_upload"]
    assert names(mcp(base, download, "tools/list")) == ["attachment_download_url"]

    unavailable = rejection(call(base, download, "unregistered_tool"))
    assert rejection(call(base, upload, "attachment_download_url", %{uri: uri})) == unavailable

    assert rejection(call(base, download, "attachment_upload", %{content_base64: ""})) ==
             unavailable

    expect(RintoPMO.AttachmentsMock, :get_attachment!, &RintoPMO.Attachments.get_attachment!/1)
    expect(RintoPMO.AttachmentsMock, :download_url, &RintoPMO.Attachments.download_url/1)

    response = call(base, download, "attachment_download_url", %{uri: uri})
    assert %{headers: %{"cache-control" => ["no-store"]}} = response
    assert %{"url" => url, "expires_in" => 300} = value(response)
    assert URI.parse(url).path == "/test-bucket/attachments/#{attachment.id}"

    assert %{status: 204} = web(base, :delete, @management <> "/" <> download_id)
    assert %{status: 401} = call(base, download, "attachment_download_url", %{uri: uri})
  end

  test "MCP responses are not published as endpoint telemetry; other API responses are", %{
    base: base
  } do
    agent = insert(:multica_agent)
    {_id, token} = issue(base, agent, ["tool:attachment_download_url"])
    attachment = insert(:attachment)
    uri = "rinto://attachment/#{attachment.id}"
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

    expect(RintoPMO.AttachmentsMock, :get_attachment!, &RintoPMO.Attachments.get_attachment!/1)
    expect(RintoPMO.AttachmentsMock, :download_url, &RintoPMO.Attachments.download_url/1)

    assert %{status: 200} = mcp(base, token, "tools/list")
    assert %{status: 200} = call(base, token, "attachment_download_url", %{uri: uri})

    # Telemetry fires before the adapter sends the response, so the silence
    # is already complete once the client has the answer.
    refute_received {:endpoint_stop, _path}

    # Control: the same listener does see a request that goes through the plug.
    assert %{status: 200} = web(base, :get, "/api/v1/actors/me")
    assert_received {:endpoint_stop, "/api/v1/actors/me"}
  end

  test "MCP JSON uploads accept exactly 20 MB decoded and refuse one byte more", %{base: base} do
    agent = insert(:multica_agent)
    {_id, token} = issue(base, agent, ["tool:attachment_upload"])
    bytes = ImageFixtures.png_of_size(@image_limit)
    expect_one_image_write(bytes)

    exact = Base.encode64(bytes)
    assert byte_size(exact) == 26_666_668

    assert %{"attachment" => %{"byte_size" => @image_limit, "mime_type" => "image/png"}} =
             value(call(base, token, "attachment_upload", %{content_base64: exact}))

    oversize = Base.encode64(ImageFixtures.png_of_size(@image_limit + 1))
    assert byte_size(oversize) == byte_size(exact)

    assert %{
             status: 200,
             body: %{"result" => %{"isError" => true, "content" => [%{"text" => error}]}}
           } =
             call(base, token, "attachment_upload", %{content_base64: oversize})

    assert error =~ "413 (image_too_large)"
    assert error =~ "byte_size: 20000001"
    assert error =~ "limit: 20000000"
  end

  test "REST multipart uploads accept exactly 20 MB and refuse one byte more", %{base: base} do
    bytes = ImageFixtures.png_of_size(@image_limit)
    expect_one_image_write(bytes)

    assert %{
             status: 201,
             body: %{"data" => %{"byte_size" => @image_limit, "mime_type" => "image/png"}}
           } =
             multipart_upload(base <> "/api/v1/attachments", bytes)

    assert %{
             status: 413,
             body: %{
               "error" => "image_too_large",
               "details" => %{"byte_size" => 20_000_001, "limit" => @image_limit}
             }
           } =
             multipart_upload(
               base <> "/api/v1/attachments",
               ImageFixtures.png_of_size(@image_limit + 1)
             )
  end

  test "larger envelopes are confined to the upload route and parser combinations", %{base: base} do
    too_big = :binary.copy("x", 8_000_001)

    assert %{status: 413} =
             Req.post!(base <> "/api/v1/attachments", json: %{oversize: too_big}, retry: false)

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

    for path <- ["/api/v1/projects", "/mcp"] do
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
    keys = ~w(workset_create workset_document_create workset_document_show
              workset_document_update workset_document_revisions workset_document_revision)

    {_id, token} = issue(base, human, Enum.map(keys, &"tool:#{&1}"))

    %{"id" => book} = value(call(base, token, "workset_create", %{title: "Prototype review"}))

    original = """
    # Workspace

    ```html title="A · Checklist"
    <button onclick="this.textContent = 'Done'">Review copy</button>
    ```

    ```html title="B · Board"
    <div>To do</div><div>Done</div>
    ```
    """

    assert %{"id" => doc, "version" => 1, "markdown" => ^original} =
             value(
               call(base, token, "workset_document_create", %{
                 workset_id: book,
                 title: "Today's workspace",
                 markdown: original
               })
             )

    ids = %{workset_id: book, document_id: doc}
    assert %{"version" => 1} = value(call(base, token, "workset_document_show", ids))

    edited = String.replace(original, "Review copy", "Review text")
    update = Map.merge(ids, %{base_version: 1, markdown: edited})
    assert %{"version" => 2} = value(call(base, token, "workset_document_update", update))

    assert %{body: %{"result" => %{"isError" => true, "content" => [%{"text" => error}]}}} =
             call(base, token, "workset_document_update", %{update | markdown: "stale write"})

    assert error =~ "stale_review_document"

    assert %{status: 200, body: %{"data" => %{"version" => 2, "markdown" => ^edited}}} =
             web(base, :get, "/api/v1/worksets/#{book}/documents/#{doc}")

    assert %{"revisions" => [%{"version" => 2}, %{"version" => 1, "id" => rev}]} =
             value(call(base, token, "workset_document_revisions", ids))

    assert %{"version" => 1, "markdown" => ^original} =
             value(
               call(base, token, "workset_document_revision", Map.put(ids, :revision_id, rev))
             )
  end

  test "management is human-only, strict, one-time, and private in storage and app logs", %{
    base: base,
    current_actor: human
  } do
    agent = insert(:multica_agent)
    archived = insert(:multica_agent, enabled: false, archived_at: DateTime.utc_now())
    historical = insert(:actor)
    payload = %{"actor_id" => agent.id, "capability_keys" => ["tool:workset_list"]}

    assert %{status: 200, body: catalog} = web(base, :get, @management <> "/catalog")

    assert MapSet.new(catalog["actors"]) ==
             MapSet.new([
               %{"id" => human.id, "name" => human.name, "kind" => "human"},
               %{"id" => agent.id, "name" => agent.name, "kind" => "agent"}
             ])

    refute Map.has_key?(catalog, "agents")
    aliases = ReviewTools.aliases()
    expected = Enum.reject(Toolsets.names(:all), &Map.has_key?(aliases, &1))
    assert Enum.map(catalog["tools"], & &1["name"]) == expected
    assert Enum.sum(Enum.map(catalog["tools"], &length(&1["aliases"]))) == map_size(aliases)
    assert catalog["resources"] == [] and catalog["resource_templates"] == []

    assert Enum.find(catalog["tools"], &(&1["key"] == "tool:workset_list"))["aliases"] == [
             "review_list"
           ]

    for bad_keys <- [
          ["tool:*"],
          ["tool:review_list"],
          ["tool:unknown"],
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
        assert names(mcp(base, token, "tools/list")) == ["review_list", "workset_list"]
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
             ~w(actor capability_keys id issued_at revoked_at status)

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
    {id, _token} = issue(base, human, [])
    payload = %{actor_id: human.id, capability_keys: []}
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

  test "a tool grant does not bypass task ownership or allow proposal impersonation or publication",
       %{base: base} do
    holder = insert(:multica_agent)
    other = insert(:multica_agent)
    task = insert(:task, assignee_id: holder.id)
    revision = insert(:document_revision)
    keys = ["tool:task_start", "tool:doc_propose"]
    {_, holder_token} = issue(base, holder, keys)
    {_, other_token} = issue(base, other, keys)

    expect(RintoPMO.TasksMock, :get_task!, 2, &Tasks.get_task!/1)
    expect(RintoPMO.TasksMock, :transition_task, 2, &Tasks.transition_task/4)
    args = %{"task_id" => task.id}

    assert %{body: %{"result" => %{"isError" => true}}} =
             call(base, other_token, "task_start", args)

    assert Repo.get!(Task, task.id).status == :open
    assert value(call(base, holder_token, "task_start", args))["status"] == "in_progress"
    assert Repo.get!(Task, task.id).status == :in_progress

    args = %{
      "document_id" => revision.document_id,
      "base_revision_id" => revision.id,
      "title" => "Proposed only"
    }

    assert %{body: %{"result" => %{"isError" => true}}} =
             call(base, other_token, "doc_propose", Map.put(args, "agent_id", holder.id))

    assert Repo.aggregate(BlockProposal, :count) == 0

    expect(RintoPMO.DocumentsMock, :get_document!, &Documents.get_document!/1)
    expect(RintoPMO.DocumentsMock, :propose_title, &Documents.propose_title/2)

    assert %{body: %{"result" => %{"content" => [%{"text" => report}]}}} =
             call(base, holder_token, "doc_propose", args)

    assert report =~ "awaiting review"
    assert %BlockProposal{actor_id: actor_id, status: :live} = Repo.one!(BlockProposal)
    assert actor_id == holder.id

    assert rejection(call(base, holder_token, "doc_publish")) ==
             rejection(call(base, holder_token, "unregistered_tool"))

    assert Repo.get!(DocumentRevision, revision.id).is_latest
    assert Repo.aggregate(DocumentRevision, :count) == 1
  end

  test "human and agent grants preserve their attribution and can be revoked independently", %{
    base: base,
    current_actor: human
  } do
    agent = insert(:multica_agent)
    revision = insert(:document_revision)
    {agent_id, agent_token} = issue(base, agent, ["tool:doc_annotation_reply"])
    {human_id, human_token} = issue(base, human, ["tool:doc_annotate"])

    assert names(mcp(base, human_token, "tools/list")) == ["doc_annotate"]
    assert names(mcp(base, agent_token, "tools/list")) == ["doc_annotation_reply"]

    note = %{"document_id" => revision.document_id, "body" => "Human note"}
    unavailable = rejection(call(base, human_token, "unregistered_tool"))
    assert rejection(call(base, agent_token, "doc_annotate", note)) == unavailable
    assert Repo.aggregate(Annotation, :count) == 0

    expect(RintoPMO.DocumentsMock, :get_document!, 2, &Documents.get_document!/1)
    expect(RintoPMO.AnnotationsMock, :create_annotation, &Annotations.create_annotation/2)
    expect(RintoPMO.AnnotationsMock, :get_annotation!, &Annotations.get_annotation!/2)
    expect(RintoPMO.AnnotationsMock, :create_reply, &Annotations.create_reply/2)

    assert %{status: 200, body: %{"result" => %{"content" => [%{"text" => annotation_report}]}}} =
             call(base, human_token, "doc_annotate", note)

    annotation = Repo.one!(Annotation)
    assert annotation_report =~ annotation.id
    assert annotation.actor_id == human.id
    reply = %{note | "body" => "Agent reply"} |> Map.put("annotation_id", annotation.id)
    assert rejection(call(base, human_token, "doc_annotation_reply", reply)) == unavailable
    assert Repo.aggregate(AnnotationReply, :count) == 0

    assert %{status: 200, body: %{"result" => %{"content" => [%{"text" => reply_report}]}}} =
             call(base, agent_token, "doc_annotation_reply", reply)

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
    assert names(mcp(base, agent_token, "tools/list")) == ["doc_annotation_reply"]
    assert %{body: %{"tokens" => listed}} = web(base, :get, @management)

    assert Map.new(listed, &{&1["id"], &1["status"]}) == %{
             agent_id => "active",
             human_id => "revoked"
           }
  end

  test "a human grant does not override the existing agent-only proposal rule", %{
    base: base,
    current_actor: human
  } do
    revision = insert(:document_revision)
    {_, human_token} = issue(base, human, ["tool:doc_propose"])
    expect(RintoPMO.DocumentsMock, :get_document!, &Documents.get_document!/1)
    expect(RintoPMO.DocumentsMock, :propose_title, &Documents.propose_title/2)

    assert %{body: %{"result" => %{"isError" => true, "content" => [%{"text" => message}]}}} =
             call(base, human_token, "doc_propose", %{
               "document_id" => revision.document_id,
               "base_revision_id" => revision.id,
               "title" => "Not allowed"
             })

    assert message =~ "422 (invalid_proposal_agent)"
    assert Repo.aggregate(BlockProposal, :count) == 0
  end

  test "disabling the human actor makes it unavailable for new and existing MCP credentials", %{
    base: base,
    current_actor: human
  } do
    {id, token} = issue(base, human, ["tool:project_list"])
    assert names(mcp(base, token, "tools/list")) == ["project_list"]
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
    {_id, token} = issue(base, agent, ["tool:project_list"])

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

  defp expect_one_image_write(bytes) do
    Req.Test.set_req_test_to_shared()
    Req.Test.verify_on_exit!()
    expect(AttachmentsMock, :create_attachment, 2, &Attachments.create_attachment/1)
    digest = :crypto.hash(:sha256, bytes)

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "PUT"
      assert {:ok, uploaded, conn} = Plug.Conn.read_body(conn, length: @image_limit)
      assert byte_size(uploaded) == @image_limit
      assert :crypto.hash(:sha256, uploaded) == digest
      Plug.Conn.send_resp(conn, 200, "")
    end)
  end

  defp multipart_upload(url, bytes) do
    Req.post!(url,
      headers: bearer(Actors.configured_token()),
      form_multipart: [file: {bytes, filename: "upload.png", content_type: "image/png"}],
      retry: false
    )
  end

  defp issue(base, actor, keys) do
    actor_id = actor.id

    assert %{
             status: 201,
             body: %{
               "token" => token,
               "credential" => %{"id" => id, "actor" => %{"id" => ^actor_id}}
             }
           } = web(base, :post, @management, %{actor_id: actor_id, capability_keys: keys})

    {id, token}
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
    headers = if params["name"], do: [{"mcp-name", params["name"]} | headers], else: headers
    {headers, put_in(envelope["params"], Map.put(params, "_meta", meta))}
  end

  defp protocol(headers, envelope, @legacy),
    do: {[{"mcp-protocol-version", @legacy} | headers], envelope}

  defp call(base, token, name, args \\ %{}),
    do: mcp(base, token, "tools/call", %{"name" => name, "arguments" => args})

  defp names(%{status: 200, body: body}) when is_binary(body) do
    assert ["data: " <> json] =
             Enum.filter(String.split(body, "\n"), &String.starts_with?(&1, "data: {"))

    names(%{status: 200, body: JSON.decode!(json)})
  end

  defp names(response) do
    assert %{status: 200, body: %{"result" => %{"tools" => tools}}} = response
    Enum.sort(Enum.map(tools, & &1["name"]))
  end

  defp value(response) do
    assert %{status: 200, body: %{"result" => %{"content" => [%{"text" => text}]}}} = response
    JSON.decode!(text)
  end

  defp rejection(response) do
    assert %{status: status, body: %{"error" => %{"code" => code}}} = response
    {status, code}
  end
end
