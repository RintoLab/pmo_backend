defmodule RintoPMOWeb.MCP.CaseToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  alias RintoPMO.{Documents, MCPCredentials, Properties, Reviews}
  alias RintoPMO.Knowledge.{FactRevision, Habits}
  alias RintoPMO.References.Web
  alias RintoPMOWeb.{CaseAPI, KnowledgeAPI}

  @version "2026-07-28"
  @cases ~w(case-list case-register case-show case-history case-revise)
  @habits ~w(habit-show habit-register habit-propose_correction habit-confirm habit-reject)
  @links ~w(habit-list_cases case-list_habit_revisions)

  setup %{current_actor: owner} do
    agent = insert(:multica_agent)

    {:ok, %{options: [%{id: label}]}} =
      Properties.create_property(
        %{"name" => "project", "options" => [%{"value" => "atlas"}]},
        %{actor_id: owner.id, channel: "http_api"}
      )

    snapshot = %{
      "label_ids" => [label],
      "subject" => "Export",
      "background" => "offline",
      "conditions" => "small",
      "decision" => "CSV",
      "decided_at" => nil,
      "options" => [%{"key" => "a", "summary" => "CSV", "tradeoff" => "plain"}],
      "selected_key" => "a",
      "decision_kind" => "joint",
      "decider_ids" => [owner.id, agent.id],
      "attribution_basis" => "both explicitly agreed",
      "reasons" => [%{"key" => "r", "kind" => "unknown"}],
      "sources" => [
        %{"key" => "s", "kind" => "discussion", "purpose" => "decision", "summary" => "agreed"}
      ]
    }

    cmd = %{
      "snapshot" => snapshot,
      "request_id" => "record",
      "participation_confirmed" => true,
      "sharing_confirmed" => true
    }

    %{
      cmd: cmd,
      agent: agent,
      label: label,
      full: issue(owner, agent, @cases ++ @habits ++ @links)
    }
  end

  test "REST and MCP share exact versions, errors, grants and actor-scoped replay",
       %{conn: conn, cmd: cmd, full: full, label: label, current_actor: owner} do
    receipt = save(conn, "/cases", cmd)
    %{"case_id" => c, "revision_id" => v, "status" => "created"} = receipt
    owner_token = issue(owner, owner, @cases)
    assert ^receipt = value(owner_token, "case-register", cmd)
    path = "/cases/#{c}"
    original = read(conn, path)
    assert original == value(full, "case-show", %{case_id: c, revision_id: v})
    assert original["registered_by"]["id"] == owner.id
    assert original["previous_revision_id"] == nil
    assert %{"items" => [%{"case_id" => ^c}]} = value(full, "case-list", %{label_ids: [label]})

    edit =
      cmd
      |> put_in(["snapshot", "decision"], "corrected")
      |> Map.merge(%{"change_note" => "typo", "expected_revision_id" => v})

    change = Map.put(edit, "case_id", c)

    assert %{"revision_id" => new, "version" => 2, "status" => "revised"} =
             value(full, "case-revise", change)

    assert read(conn, path <> "/revisions/#{v}")["current_revision_id"] == new

    assert %{"items" => [%{"revision_id" => ^new}, %{"revision_id" => ^v}]} =
             value(full, "case-history", %{case_id: c})

    assert %{"error" => "case_revision_conflict", "details" => %{"current_revision_id" => ^new}} =
             save(conn, path <> "/revisions", edit, 409)

    assert %{"error" => "request_id_conflict"} =
             save(conn, "/cases", put_in(cmd, ["snapshot", "decision"], "different"), 409)

    assert %{"error" => "not_found"} = read(conn, path <> "/revisions/#{UUIDv7.generate()}", 404)
    assert %{"details" => %{"label_ids" => ["required"]}} = read(conn, "/cases", 422)

    assert %{"error" => "validation_error"} =
             read(conn, "/cases?label_match=any&label_ids=#{label},#{UUIDv7.generate()}", 422)

    invalid =
      put_in(cmd, ["snapshot", "reasons"], [
        %{"key" => "x", "kind" => "unknown", "text" => "do not echo"}
      ])

    assert %{"details" => %{"fields" => ["invalid"]}} = save(conn, "/cases", invalid, 422)
    assert ["no-store"] == get_resp_header(get(build_conn(), "/api/v1/cases"), "cache-control")
  end

  test "exact issue pins, max integers and signed pagination", %{
    conn: conn,
    cmd: cmd,
    label: label,
    full: full
  } do
    workspace = UUIDv7.generate()
    issue = UUIDv7.generate()

    s = %{
      "key" => "pin",
      "kind" => "issue",
      "workspace_id" => workspace,
      "issue_id" => issue,
      "purpose" => "conditions",
      "summary" => "summary"
    }

    max = 9_007_199_254_740_991

    sources = [
      Map.put(s, "description_revision", max),
      Map.merge(s, %{
        "key" => "comment",
        "comment_id" => UUIDv7.generate(),
        "comment_revision" => max
      })
    ]

    first = put_in(cmd, ["snapshot", "sources"], sources)
    %{"case_id" => id} = value(full, "case-register", first)
    assert read(conn, "/cases/#{id}")["snapshot"]["sources"] == sources
    second = save(conn, "/cases", first)
    query = "/cases?label_ids=#{label}&workspace_id=#{workspace}&issue_id=#{issue}&limit=1"
    assert %{"items" => [item], "next_cursor" => cursor} = read(conn, query)
    assert item["case_id"] == second["case_id"]
    assert byte_size(cursor) in 1..512

    assert %{"items" => [%{"case_id" => ^id}], "next_cursor" => nil} =
             read(conn, query <> "&cursor=" <> cursor)

    assert %{"error" => "validation_error"} = read(conn, query <> "&q=csv&cursor=" <> cursor, 422)

    for bad <- [max + 1, max + 2, 0, 1.5, "1"] do
      invalid = put_in(first, ["snapshot", "sources", Access.at(1), "comment_revision"], bad)

      assert %{"details" => %{"snapshot.sources.1.comment_revision" => ["invalid"]}} =
               save(conn, "/cases", invalid, 422)
    end
  end

  test "only both-side readers can inspect a citation, even an empty one", %{
    cmd: cmd,
    agent: agent,
    current_actor: owner,
    full: full,
    conn: conn
  } do
    %{"case_id" => c, "revision_id" => r} = value(full, "case-register", cmd)
    legacy = issue(owner, agent, @habits ++ @links)
    ref = %{case_id: c, case_revision_id: r, impact_note: "exception", change_kind: "condition"}

    for refs <- [[], [ref]] do
      assert failure(legacy, "habit-register", %{
               request_id: "new",
               statement: "sample",
               case_refs: refs
             }) =~ "case_forbidden"
    end

    %{"habit_id" => h, "pending_revision_id" => v} =
      value(full, "habit-register", %{request_id: "new", statement: "sample", case_refs: [ref]})

    f = %{habit_id: h, habit_revision_id: v}
    b = %{case_id: c, case_revision_id: r}
    assert failure(legacy, "habit-list_cases", f) =~ "case_forbidden"
    assert failure(legacy, "case-list_habit_revisions", b) =~ "case_forbidden"

    assert failure(legacy, "habit-propose_correction", %{
             id: h,
             base_revision_id: v,
             request_id: "try",
             case_refs: []
           }) =~ "case_forbidden"

    assert %{"items" => [row]} = value(full, "habit-list_cases", f)
    assert row["classification"] == "current_pending"
    assert row["habit_subject"] == nil
    assert %{"items" => [^row]} = read(conn, "/cases/#{c}/habit-revisions?case_revision_id=#{r}")

    assert %{"items" => [^row]} =
             value(full, "case-list_habit_revisions", %{case_id: c, all_versions: true})

    assert %{"items" => [^row]} = read(conn, "/habits/#{h}/revisions/#{v}/cases")
    assert %{"items" => [^row]} = value(full, "case-list_habit_revisions", b)
  end

  test "source capability is required even on replay, but not for an unchanged inherited pin", %{
    conn: conn,
    full: full,
    cmd: cmd,
    agent: agent,
    current_actor: owner
  } do
    {:ok, book} = Reviews.create_review(%{title: "Case evidence"})
    {:ok, doc} = Reviews.create_document(book.id, %{title: "Notes", markdown: "private-draft"})

    {:ok, official} =
      Documents.create_document(%{title: "Spec", markdown: "private-doc", actor_id: owner.id})

    grant = issue(owner, agent, @cases ++ ~w(draft_book-show_document document-get_content))

    source = %{
      "key" => "s",
      "summary" => "safe",
      "purpose" => "decision",
      "kind" => "draft_book",
      "draft_book_id" => book.id,
      "document_id" => doc.id,
      "version" => 1
    }

    source2 = %{
      "key" => "t",
      "summary" => "safe",
      "purpose" => "decision",
      "kind" => "document",
      "document_id" => official.id,
      "revision_id" => official.latest_revision.id
    }

    payload = put_in(cmd, ["snapshot", "sources"], [source, source2])
    assert failure(full, "case-register", payload) =~ "case_forbidden"

    bad =
      put_in(payload, ["snapshot", "sources", Access.at(0), "draft_book_id"], UUIDv7.generate())

    assert failure(grant, "case-register", bad) =~ "unavailable"
    %{"case_id" => id, "revision_id" => v} = value(grant, "case-register", payload)
    assert failure(full, "case-register", payload) =~ "case_forbidden"
    {:ok, _} = Reviews.update_document(book.id, doc.id, %{base_version: 1, markdown: "new"})

    revision =
      payload
      |> put_in(["snapshot", "background"], "corrected")
      |> Map.merge(%{
        "case_id" => id,
        "expected_revision_id" => v,
        "change_note" => "new background"
      })

    assert failure(
             full,
             "case-revise",
             put_in(revision, ["snapshot", "sources", Access.at(0), "anchor"], "new")
           ) =~ "case_forbidden"

    assert %{"version" => 2} = value(full, "case-revise", revision)
    assert %{"version" => 2} = value(full, "case-revise", revision)
    detail = read(conn, "/cases/#{id}")
    refute JSON.encode!(detail) =~ "private-"
    assert [%{"revision_id" => pin, "version" => 1}, ^source2] = detail["snapshot"]["sources"]
    assert is_binary(pin)
  end

  test "the human selector is MCP-only, stated reasons must cite this snapshot", %{
    conn: conn,
    cmd: cmd,
    current_actor: owner
  } do
    token = issue(owner, owner, ~w(case-register))

    p =
      cmd
      |> put_in(["snapshot", "decider_ids"], ["human"])
      |> put_in(["snapshot", "decision_kind"], "human")
      |> put_in(["snapshot", "reasons"], [
        %{
          "key" => "z",
          "kind" => "stated",
          "actor_id" => "human",
          "source_key" => "s",
          "text" => "agreed"
        }
      ])

    assert failure(
             token,
             "case-register",
             put_in(p, ["snapshot", "reasons", Access.at(0), "source_key"], "other")
           ) =~ "unavailable"

    %{"case_id" => id} = value(token, "case-register", p)
    assert %{"error" => "validation_error"} = save(conn, "/cases", p, 422)

    assert read(conn, "/cases/#{id}")["snapshot"]["deciders"] == [
             %{"id" => owner.id, "name" => owner.name, "kind" => "human"}
           ]
  end

  test "oversized snapshots, malformed JSON, query injection and non-object input cannot reserve a key",
       %{conn: conn, cmd: cmd} do
    too_big =
      cmd
      |> put_in(["snapshot", "conditions"], x(2048))
      |> put_in(["snapshot", "background"], x(2048))
      |> put_in(["snapshot", "decision"], x(1024))

    assert %{"details" => %{"snapshot" => ["too_large"]}} = save(conn, "/cases", too_big, 422)
    save(conn, "/cases?query=1", cmd, 422)
    save(conn, "/cases", [cmd], 422)

    broken =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/cases", "{broken")

    assert ["no-store"] == get_resp_header(broken, "cache-control")
    assert %{"error" => "bad_request"} = json_response(broken, 400)
    assert %{"status" => "created"} = save(conn, "/cases", cmd)
  end

  test "the forward cursor follows the final emitted row after shrinking, and cannot cross actors",
       %{cmd: cmd, full: full, current_actor: owner} do
    refs =
      for index <- 1..3 do
        input =
          cmd
          |> put_in(["snapshot", "conditions"], x(1900))
          |> Map.put("request_id", to_string(index))

        %{"case_id" => c, "revision_id" => r} = value(full, "case-register", input)
        %{case_id: c, case_revision_id: r, impact_note: x(800), change_kind: "both", effect: nil}
      end

    request = %{statement: "three", request_id: "many", case_refs: Enum.reverse(refs)}
    %{"habit_id" => h, "pending_revision_id" => v} = value(full, "habit-register", request)
    f = %{habit_id: h, habit_revision_id: v}
    first = value(full, "habit-list_cases", f)
    assert [one] = first["items"]
    other = issue(owner, owner, @links ++ ~w(case-show habit-show))
    continuation = Map.put(f, :cursor, first["next_cursor"])
    assert failure(other, "habit-list_cases", continuation) =~ "cursor"
    second = value(full, "habit-list_cases", continuation)
    assert [two] = second["items"]

    assert %{"items" => [three], "next_cursor" => nil} =
             value(full, "habit-list_cases", %{continuation | cursor: second["next_cursor"]})

    assert Enum.map([one, two, three], & &1["case_id"]) == Enum.sort(Enum.map(refs, & &1.case_id))
  end

  test "normalization may expand a legal subject without changing the stored revision", %{
    cmd: cmd,
    full: full
  } do
    %{"case_id" => c, "revision_id" => r} = value(full, "case-register", cmd)
    ref = %{case_id: c, case_revision_id: r, impact_note: "example", change_kind: "both"}

    subject =
      String.duplicate("p", 425) <>
        " https://pmo.example.test:8443/r/document/" <> UUIDv7.generate()

    assert byte_size(subject) <= 512
    expanded = Web.normalize(subject)
    assert byte_size(expanded) > 512

    %{"habit_id" => h, "pending_revision_id" => v} =
      value(full, "habit-register", %{
        subject: subject,
        request_id: "normalize",
        statement: "first",
        case_refs: [ref]
      })

    assert %{"items" => [%{"habit_subject" => nil, "content_seq" => 1}]} =
             value(full, "habit-list_cases", %{habit_id: h, habit_revision_id: v})

    assert %{"items" => [%{"habit_subject" => nil, "content_seq" => 1}]} =
             value(full, "case-list_habit_revisions", %{case_id: c, case_revision_id: r})

    assert RintoPMO.Repo.get!(FactRevision, v).subject == expanded
  end

  test "sensitive inputs are not in request logs", %{
    conn: conn,
    cmd: cmd,
    full: full,
    label: label
  } do
    marker = "SENSITIVE-CASE-286"
    payload = put_in(cmd, ["snapshot", "background"], marker)

    logs =
      capture_log([level: :debug], fn ->
        save(conn, "/cases", payload)
        save(conn, "/cases", payload)
        save(conn, "/cases", Map.put(payload, "request_id", marker))
        read(conn, "/cases?label_ids=#{label}&q=#{marker}")
        save(conn, "/cases", Map.put(payload, "sharing_confirmed", false), 422)
        value(full, "case-register", payload)
      end)

    refute logs =~ marker
  end

  defp x(n), do: "a" <> String.duplicate(<<1>>, n - 2) <> "b"

  test "a short title cannot admit a citation that breaks on later implicit inheritance", %{
    cmd: cmd,
    agent: agent,
    current_actor: owner,
    full: full
  } do
    legacy = issue(owner, agent, @habits)

    input =
      cmd
      |> put_in(["snapshot", "subject"], x(256))
      |> put_in(["snapshot", "conditions"], x(2048))
      |> put_in(["snapshot", "options", Access.at(0), "summary"], x(512))
      |> put_in(["snapshot", "decision"], x(650))

    %{"case_id" => c, "revision_id" => r} = value(full, "case-register", input)

    ref = %{
      case_id: c,
      case_revision_id: r,
      impact_note: x(851),
      change_kind: "preference",
      effect: "exception"
    }

    row =
      Map.merge(ref, %{
        case_version: 1,
        case_subject: x(256),
        conditions: x(2048),
        selected_key: "a",
        selected_summary: x(512),
        decision: x(650)
      })

    assert CaseAPI.fits_citation?(row)
    refute CaseAPI.fits_citation?(%{row | impact_note: x(852)})
    reg = %{request_id: "initial", subject: "A", statement: "decision"}

    assert failure(
             full,
             "habit-register",
             Map.put(reg, :case_refs, [%{ref | impact_note: x(1024)}])
           ) =~ "too_large"

    for {refs, key} <- [{[ref], "initial"}, {[], "none"}] do
      %{"habit_id" => h, "pending_revision_id" => a} =
        value(full, "habit-register", Map.merge(reg, %{case_refs: refs, request_id: key}))

      value(legacy, "habit-confirm", %{id: h, revision_id: a, expected_current_revision_id: nil})
      new = %{id: h, base_revision_id: a, subject: x(512), request_id: "next"}
      assert %{"revision_id" => n} = answer = value(legacy, "habit-propose_correction", new)
      assert map_size(answer) == 1
      assert ^answer = value(legacy, "habit-propose_correction", new)

      assert %{"revision_id" => ^n, "status" => "unchanged"} =
               value(legacy, "habit-propose_correction", %{new | request_id: "copy"})

      value(legacy, "habit-confirm", %{id: h, revision_id: n, expected_current_revision_id: a})
      assert ^answer = value(legacy, "habit-propose_correction", new)
      page = value(full, "habit-list_cases", %{habit_id: h, habit_revision_id: n})
      assert length(page["items"]) == length(refs)

      for item <- page["items"] do
        assert item["habit_subject"] == x(512)
        assert item["impact_note"] == x(851)

        query = %{case_id: c, case_revision_id: r}
        back = value(full, "case-list_habit_revisions", query)

        assert back["items"] == [item]
        assert is_binary(back["next_cursor"])

        for protocol <- FastestMCP.supported_protocol_versions(), data <- [page, back] do
          assert KnowledgeAPI.encoded_size(data, protocol_version: protocol) <= 65_536
        end

        next =
          value(full, "case-list_habit_revisions", Map.put(query, :cursor, back["next_cursor"]))

        assert %{
                 "items" => [%{"habit_revision_id" => ^a, "habit_subject" => "A"}],
                 "next_cursor" => nil
               } = next

        again = %{new | base_revision_id: n, request_id: "again", subject: "successor"}
        %{"revision_id" => third} = value(legacy, "habit-propose_correction", again)
        target = %{habit_id: h, habit_revision_id: third}

        assert %{"items" => [%{"classification" => "current_pending", "base_revision_id" => ^n}]} =
                 value(full, "habit-list_cases", target)

        correction =
          input
          |> put_in(["snapshot", "decision"], "amended")
          |> Map.merge(%{"case_id" => c, "expected_revision_id" => r, "change_note" => "updated"})

        %{"revision_id" => updated} = value(full, "case-revise", correction)
        assert {:ok, _} = Habits.archive(%{ids: [h]}, %{actor_id: owner.id, channel: "http_api"})

        assert %{
                 "items" => [
                   %{
                     "classification" => "superseded",
                     "case_current_revision_id" => ^updated,
                     "case_revision_id" => ^r,
                     "archived_at" => time
                   }
                 ]
               } = value(full, "habit-list_cases", target)

        assert is_binary(time)

        assert value(full, "case-list_habit_revisions", %{case_id: c, case_revision_id: updated})[
                 "items"
               ] == []
      end
    end
  end

  defp read(conn, path, status \\ 200),
    do: conn |> get("/api/v1" <> path) |> json_response(status)

  defp save(conn, path, body, status \\ 200) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1" <> path, JSON.encode!(body))
    |> json_response(status)
  end

  defp issue(owner, actor, names) do
    {:ok, _, token} = MCPCredentials.issue(owner, actor.id, Enum.map(names, &"tool:#{&1}"))
    token
  end

  defp value(token, name, args) do
    assert %{"result" => %{"structuredContent" => data, "content" => [%{"text" => text}]}} =
             call(token, name, args)

    assert JSON.decode!(text) == data
    data
  end

  defp failure(token, name, args) do
    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             call(token, name, args)

    text
  end

  defp call(token, name, args) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @version,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    body = %{
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: %{name: name, arguments: args, _meta: meta}
    }

    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("mcp-name", name)
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", "tools/call")
    |> post("/mcp", JSON.encode!(body))
    |> json_response(200)
  end
end
