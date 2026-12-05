defmodule RintoPMOWeb.V1.KnowledgeControllerTest do
  use RintoPMOWeb.MCPHelpers, async: false

  import RintoPMOWeb.MCPHelpers

  alias FastestMCP.Transport.Serializer
  alias RintoPMO.AIMock
  alias RintoPMO.Knowledge.{FactIndex, FactRevision, Facts}
  alias RintoPMO.Repo
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  test "MCP registration is idempotent and Web projects the independent archive and confirmation axes",
       %{current_actor: agent} do
    input = %{
      body: "Attach acceptance evidence to PRs.",
      reference: "SCENE-42",
      source: "RINTO-27",
      request_id: "h1"
    }

    assert %{"habit_id" => id, "confirmed" => false, "archived" => false} = register_habit(input)
    assert %{"habit_id" => ^id} = register_habit(input)

    assert refusal!(call(All, "habit_register", stringify(%{input | body: "Other words"}))) =~
             "request_id_conflict"

    assert {:error, %FastestMCP.Error{code: :invalid_params}} =
             call(All, "habit_register", stringify(Map.put(input, :confirmed_by, agent.id)))

    assert [%{"id" => ^id, "confirmed" => false}] = archive_habits([id, id])

    creator = agent.id

    assert %{
             "detail" => %{
               "actor_id" => ^creator,
               "body" => "Attach acceptance evidence to PRs.",
               "reference" => "SCENE-42",
               "registered_via" => %{"channel" => "mcp", "source" => "RINTO-27"},
               "archived_via" => %{"channel" => "mcp"},
               "archived" => true,
               "confirmed" => false
             }
           } = get(shared(), library("habit", id: id)) |> json_response(200)

    assert %{"records" => [%{"id" => ^id}]} =
             get(shared(), library("habit", archived: true, confirmed: false))
             |> json_response(200)
  end

  test "all three Web confirmations require authenticated, explicit versions", %{
    human_actor: human
  } do
    human_id = human.id
    %{"habit_id" => habit} = register_habit(%{body: "规则", request_id: "http-confirm"})
    {fact, revision} = register_fact("http-confirm")
    skill = submit_skill([], "Web confirmation")

    actions = [
      {"/api/v1/habits/#{habit}/confirm", %{expected_content_seq: 1}},
      {fact_confirmation(fact), %{revision_id: revision, expected_current_revision_id: nil}},
      {"/api/v1/skills/#{skill}/confirm", %{expected_content_seq: 1}}
    ]

    invalid = put_req_header(build_conn(), "authorization", "Bearer invalid")

    for {path, body} <- actions do
      for conn <- [build_conn(), invalid] do
        assert %{"error" => "unauthorized"} = post(conn, path, body) |> json_response(401)
      end

      assert %{"error" => "validation_error"} = post(shared(), path, %{}) |> json_response(422)
      response = post(shared(), path, body)
      assert %{"status" => "confirmed"} = json_response(response, 200)
      assert get_resp_header(response, "set-cookie") == []
      assert get_resp_header(response, "cache-control") == ["no-store"]
    end

    assert %{"status" => "already_confirmed", "confirmed_by" => ^human_id} = confirm_habit(habit)

    assert %{"status" => "already_confirmed", "confirmed_by" => ^human_id} =
             confirm_fact(fact, revision, nil)

    assert %{"markdown" => "规则", "count" => 1, "byte_length" => 6} = skill()
  end

  test "live revision approval and new decisions do not depend on publishing MCP", %{
    current_actor: agent
  } do
    audit = %{actor_id: agent.id, channel: "mcp"}

    assert {:ok, %{"fact_id" => id, "pending_revision_id" => rev}} =
             Facts.register(%{subject: "Topic", statement: "A", request_id: "v2-http"}, audit)

    approval = "/api/v1/facts/#{id}/revisions/#{rev}/approval"
    reject = "/api/v1/facts/#{id}/reject"
    explore = "/api/v1/facts/#{id}/explorations"
    request = %{revision_id: rev, request_id: "http-research", question: "What supports this?"}

    assert %{"error" => "unauthorized"} = get(build_conn(), approval) |> json_response(401)

    assert %{"error" => "unauthorized"} =
             post(build_conn(), reject, request) |> json_response(401)

    assert %{"error" => "unauthorized"} =
             post(build_conn(), explore, request) |> json_response(401)

    view = get(shared(), approval)
    assert get_resp_header(view, "cache-control") == ["no-store"]

    assert %{"classification" => "current_pending", "reviewable" => true} =
             json_response(view, 200)

    assert %{
             "exploration_request_id" => req,
             "revision_id" => ^rev,
             "pending_revision_id" => ^rev
           } =
             post(shared(), explore, request) |> json_response(200)

    assert %{"exploration_request_id" => ^req} =
             post(shared(), explore, request) |> json_response(200)

    assert %{"status" => "rejected"} =
             post(shared(), reject, %{revision_id: rev}) |> json_response(200)

    assert %{"classification" => "rejected", "reviewable" => false} =
             get(shared(), approval) |> json_response(200)

    assert %{"error" => "fact_revision_conflict", "details" => %{"pending_revision_id" => nil}} =
             post(shared(), fact_confirmation(id), %{
               revision_id: rev,
               expected_current_revision_id: nil
             })
             |> json_response(409)
  end

  test "the cutover removes generic REST and former project-scoped fact routes" do
    id = UUIDv7.generate()

    paths = [
      {:get, "/api/v1/habits"},
      {:post, "/api/v1/habits"},
      {:get, "/api/v1/habits/temporary-skill"},
      {:post, "/api/v1/habits/archive"},
      {:get, "/api/v1/habits/#{id}"},
      {:get, "/api/v1/habits/#{id}/labels"},
      {:post, "/api/v1/habits/#{id}/labels"},
      {:delete, "/api/v1/habits/#{id}/labels/#{id}"},
      {:get, "/api/v1/labels"},
      {:get, "/api/v1/skills"},
      {:post, "/api/v1/skills"},
      {:get, "/api/v1/skills/#{id}"},
      {:get, "/api/v1/facts"},
      {:get, "/api/v1/projects/#{id}/facts"},
      {:post, "/api/v1/projects/#{id}/facts"},
      {:get, "/api/v1/projects/#{id}/facts/search"},
      {:get, "/api/v1/projects/#{id}/facts/#{id}"},
      {:post, "/api/v1/projects/#{id}/facts/#{id}/revisions/#{id}/confirm"},
      {:get, "/api/v1/confirmation-session"},
      {:post, "/api/v1/confirmation-session"}
    ]

    for {method, path} <- paths do
      assert recycle_and_dispatch(method, path).status == 404
    end
  end

  test "habit consumption follows confirmation order and excludes archived entries" do
    %{"habit_id" => first} = register_habit(%{body: "first", request_id: "h1"})
    %{"habit_id" => second} = register_habit(%{body: "second\nwith \"quotes\"", request_id: "h2"})

    confirm_habit(second)
    confirm_habit(first)
    assert %{"markdown" => "second\nwith \"quotes\"\n\nfirst", "count" => 2} = skill()

    archive_habits([second])
    assert %{"markdown" => "first", "count" => 1} = skill()

    assert %{"detail" => %{"archived" => true, "body" => "second\nwith \"quotes\""}} =
             get(shared(), library("habit", id: second)) |> json_response(200)

    confirm_habit(second)
    assert %{"markdown" => "first"} = skill()
  end

  test "fixed UTF-8 habit limits accept exact boundaries and reject one extra byte" do
    input = %{
      body: String.duplicate("é", 4_096),
      reference: String.duplicate("é", 16_384),
      request_id: "exact"
    }

    assert %{"habit_id" => _} = register_habit(input)

    for field <- [:body, :reference] do
      invalid =
        input |> Map.update!(field, &(&1 <> "x")) |> Map.put(:request_id, to_string(field))

      assert refusal!(call(All, "habit_register", stringify(invalid))) =~ "validation_error"
    end
  end

  test "MCP prompt accepts an exact encoded budget and never truncates subsequent results" do
    for index <- 1..3 do
      %{"habit_id" => id} =
        register_habit(%{body: String.duplicate("x", 8_192), request_id: "b#{index}"})

      confirm_habit(id)
    end

    assert {:ok, %{count: 3, markdown: body, byte_length: length} = result} =
             call(All, "habit_skill_read", %{})

    assert length == byte_size(body)
    budget = result |> Serializer.tool_result() |> JSON.encode_to_iodata!() |> IO.iodata_length()

    config = Application.fetch_env!(:rinto_pmo_web, KnowledgeAPI)
    put_config(:rinto_pmo_web, KnowledgeAPI, Keyword.put(config, :skill_client_bytes, budget))
    assert {:ok, ^result} = call(All, "habit_skill_read", %{})

    %{"habit_id" => overflow} = register_habit(%{body: "x", request_id: "overflow"})
    confirm_habit(overflow)
    error = refusal!(call(All, "habit_skill_read", %{}))
    assert error =~ "skill_too_large"
    assert error =~ "available_bytes: #{budget}"
  end

  test "batch archiving requires approved, complete coverage and keeps provenance" do
    %{"habit_id" => habit} = register_habit(%{body: "one", reference: "source", request_id: "s1"})
    %{"habit_id" => other} = register_habit(%{body: "two", request_id: "s2"})
    confirm_habit(habit)
    confirm_habit(other)
    skill = submit_skill([%{habit_id: habit, content_seq: 1, fully_covered: true}], "Coverage")

    assert ^skill =
             submit_skill([%{habit_id: habit, content_seq: 1, fully_covered: true}], "Coverage")

    assert refusal!(call(All, "habit_archive", %{"ids" => [habit], "skill_id" => skill})) =~
             "skill_source_conflict"

    assert %{"status" => "confirmed"} =
             post(shared(), "/api/v1/skills/#{skill}/confirm", %{expected_content_seq: 1})
             |> json_response(200)

    assert refusal!(call(All, "habit_archive", %{"ids" => [habit, other], "skill_id" => skill})) =~
             "skill_source_conflict"

    assert %{"count" => 2} = skill()
    assert [%{"id" => ^habit}] = archive_habits([habit], skill)
    assert %{"count" => 1} = skill()

    assert %{"detail" => %{"approved" => true, "sources" => [%{"habit_id" => ^habit}]}} =
             get(shared(), library("skill", id: skill)) |> json_response(200)

    assert %{"detail" => %{"skills" => [%{"id" => ^skill}], "reference" => "source"}} =
             get(shared(), library("habit", id: habit)) |> json_response(200)
  end

  test "fact library filters only by direct labels and validates selectors" do
    {unbound, _} = register_fact("unbound")
    {bound, _} = register_fact("bound")
    label = label("project", "release")
    %{"habit_id" => habit} = register_habit(%{body: "Habit only", request_id: "habit-only"})
    habit_label = label("topic", "habit only")

    mcp_result("habit_label_bind", %{id: habit, label_id: habit_label})
    mcp_result("fact_label_bind", %{id: bound, label_id: label})

    {unbound_view, bound_view} = {fact(unbound), fact(bound)}
    expected = Enum.sort_by([unbound_view, bound_view], & &1["id"])
    assert %{"records" => ^expected} = get(shared(), library("fact")) |> json_response(200)

    assert %{"records" => [^bound_view]} =
             get(shared(), library("fact", label_id: label)) |> json_response(200)

    for id <- [habit_label, UUIDv7.generate()] do
      assert %{"records" => []} =
               get(shared(), library("fact", label_id: id)) |> json_response(200)
    end

    assert %{"error" => "unauthorized"} = get(build_conn(), library("fact")) |> json_response(401)

    for params <- [[label_id: "invalid"], [project_id: UUIDv7.generate()]] do
      assert %{"error" => "validation_error"} =
               get(shared(), library("fact", params)) |> json_response(422)
    end
  end

  test "archived facts keep direct labels and protect them from cleanup" do
    {id, _} = register_fact("archived-labelled")
    label = label("topic", "archived fact only")
    unused = label("topic", "unbound")
    mcp_result("fact_label_bind", %{id: id, label_id: label})
    assert [%{"id" => ^id}] = mcp_result("fact_archive", %{ids: [id]})

    archived = fact(id)

    assert %{"records" => [^archived]} =
             get(shared(), library("fact", label_id: label)) |> json_response(200)

    assert %{"labels" => [%{"id" => ^unused}]} = mcp_result("label_cleanup", %{})
    assert %{"labels" => [%{"id" => ^unused}]} = mcp_result("label_cleanup", %{execute: true})

    assert %{"records" => [^archived]} =
             get(shared(), library("fact", label_id: label)) |> json_response(200)
  end

  test "fact search limits recall to directly labeled current confirmed revisions" do
    label = label("topic", "merge")
    {bound, a} = register_fact("bound")
    {unbound, b} = register_fact("unbound")
    confirm_fact(unbound, b, nil)
    seed_vector(b, vector(1))
    mcp_result("fact_label_bind", %{id: bound, label_id: label})
    assert [] = search("who", label)

    confirm_fact(bound, a, nil)
    seed_vector(a, vector(2))
    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nA"])

    assert [
             %{
               "fact_id" => ^bound,
               "revision_id" => ^a,
               "evidence" => %{"fact_id" => ^bound, "revision_id" => ^a}
             }
           ] = search("who", label)

    assert %{"applies_to" => "release 0.8.5", "current" => %{"evidence" => "Initial evidence"}} =
             fact(bound)
  end

  test "immutable fact candidates retain evidence and confirmation advances only the expected revision" do
    {id, a} = register_fact("facts")
    assert {^id, ^a} = register_fact("facts")
    confirm_fact(id, a, nil)
    seed_vector(a, vector(1))

    b = correction(id, a, "B")
    assert ^b = correction(id, a, "B")

    assert refusal!(
             call(All, "fact_propose_correction", %{
               "id" => id,
               "base_revision_id" => a,
               "statement" => "other",
               "evidence" => "proof",
               "request_id" => "B"
             })
           ) =~ "request_id_conflict"

    c = correction(id, a, "C")

    assert %{"pending" => pending} = fact(id)
    assert [%{"id" => ^c}] = pending

    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nA"])
    assert [%{"revision_id" => ^a, "statement" => "A"}] = search("who")

    assert %{
             "error" => "fact_revision_conflict",
             "details" => %{"current_revision_id" => ^a, "pending_revision_id" => ^c}
           } =
             post(shared(), fact_confirmation(id), %{
               revision_id: b,
               expected_current_revision_id: a
             })
             |> json_response(409)

    assert %{"current_revision_id" => ^c, "confirmed_at" => at} = confirm_fact(id, c, a)
    assert %{"confirmed_at" => ^at} = confirm_fact(id, c, a)

    assert %{
             "pending" => [],
             "current" => %{
               "id" => ^c,
               "statement" => "C",
               "evidence" => "Proof for C",
               "index" => %{"state" => "pending"}
             },
             "history" => history
           } = fact(id)

    assert Enum.any?(
             history,
             &match?(%{"id" => ^a, "evidence" => "Initial evidence", "state" => "historical"}, &1)
           )

    assert Enum.any?(history, &match?(%{"id" => ^b, "state" => "stale"}, &1))

    put_config(
      :rinto_pmo,
      FactIndex,
      Keyword.replace!(Application.fetch_env!(:rinto_pmo, FactIndex), :sync_rows, 0)
    )

    assert refusal!(call(All, "fact_search", %{"q" => "who"})) =~ "fact_index_updating"
    seed_vector(a, vector(2))
    assert refusal!(call(All, "fact_search", %{"q" => "who"})) =~ "fact_index_updating"

    expect(AIMock, :embed_documents, fn ["Merge approver\n\nrelease 0.8.5\n\nC"] ->
      {:ok, [vector(1)]}
    end)

    assert :done = FactIndex.fill()
    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nC"])
    assert [%{"revision_id" => ^c}] = search("who")
  end

  test "fact batch archive is atomic, records the actor once and keeps revisions", %{
    current_actor: agent
  } do
    {id, a} = register_fact("archive")
    confirm_fact(id, a, nil)
    seed_vector(a, vector(1))
    b = correction(id, a, "B")

    assert refusal!(call(All, "fact_archive", %{"ids" => [id, UUIDv7.generate()]})) =~ "not_found"
    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nA"])
    assert [%{"revision_id" => ^a}] = search("who")

    actor = agent.id

    assert [%{"id" => ^id, "archived_by" => ^actor, "archived_at" => at}] =
             mcp_result("fact_archive", %{ids: [id, id]})

    assert [%{"archived_at" => ^at}] = mcp_result("fact_archive", %{ids: [id]})
    assert [] = search("who")

    assert %{"current" => %{"id" => ^a}, "history" => [%{"id" => ^b}], "archived_by" => ^actor} =
             fact(id)

    assert %{"error" => "fact_archived"} =
             post(shared(), fact_confirmation(id), %{
               revision_id: b,
               expected_current_revision_id: a
             })
             |> json_response(409)
  end

  test "N5: a failed current index backs off, is visible, and can be retried directly" do
    {id, a} = register_fact("retry")
    confirm_fact(id, a, nil)

    expect(AIMock, :embed_documents, fn [_text] -> {:error, :not_configured} end)
    assert refusal!(call(All, "fact_search", %{"q" => "who"})) =~ "ai_unavailable"

    assert %{
             "current" => %{
               "index" => %{"state" => "failed", "failures" => 1, "retry_at" => time}
             }
           } =
             fact(id)

    assert {:ok, retry_at, 0} = DateTime.from_iso8601(time)
    assert DateTime.diff(retry_at, DateTime.utc_now(), :second) in 28..30
    assert :empty = FactIndex.fill()
    assert refusal!(call(All, "fact_search", %{"q" => "who"})) =~ "ai_unavailable"

    assert %{"state" => "pending"} =
             mcp_result("fact_retry_embedding", %{id: id, revision_id: a})

    expect(AIMock, :embed_documents, fn [_text] -> {:ok, [vector(1)]} end)
    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nA"])
    assert [%{"revision_id" => ^a}] = search("who")
  end

  test "fact retries double from 30 seconds and cap at 3600" do
    {id, rev} = register_fact("retry-cap")
    confirm_fact(id, rev, nil)

    for {failures, delay} <- [{1, 60}, {7, 3_600}] do
      Repo.get!(FactRevision, rev)
      |> Ecto.Changeset.change(
        embedding_failures: failures,
        embedding_retry_at: DateTime.add(DateTime.utc_now(), -5)
      )
      |> Repo.update!()

      expect(AIMock, :embed_documents, fn [_] -> {:error, :not_configured} end)
      assert {:failed, :fact_embedding_unavailable} = FactIndex.fill()
      index = Repo.get!(FactRevision, rev)
      assert index.embedding_failures == failures + 1

      assert DateTime.diff(index.embedding_retry_at, DateTime.utc_now(), :second) in (delay - 2)..delay
    end
  end

  test "fact search does not backfill a third row synchronously" do
    revisions =
      for i <- 1..3 do
        {id, rev} = register_fact("sync-#{i}", "statement #{i}")
        confirm_fact(id, rev, nil)
        rev
      end

    # No inference mock should be touched with three missing rows.
    assert refusal!(call(All, "fact_search", %{"q" => "who"})) =~ "fact_index_updating"
    seed_vector(hd(revisions), vector(1))

    expect(AIMock, :embed_documents, 2, fn [_] -> {:ok, [vector(1)]} end)
    expect(AIMock, :embed_query, fn "who" -> {:ok, vector(1)} end)

    expect(AIMock, :rerank, fn "who", texts ->
      assert length(texts) == 3
      {:ok, Enum.map(0..2, &%{index: &1, score: 1.0})}
    end)

    assert Enum.sort(Enum.map(search("who"), & &1["revision_id"])) ==
             Enum.sort(revisions)
  end

  test "one failed revision does not prevent the worker from filling another" do
    {bad_id, bad} = register_fact("worker-failed", "Unembeddable")
    {good_id, good} = register_fact("worker-ready", "Usable")
    confirm_fact(bad_id, bad, nil)
    confirm_fact(good_id, good, nil)

    expect(AIMock, :embed_documents, 2, fn
      ["Merge approver\n\nrelease 0.8.5\n\nUnembeddable"] -> {:error, :not_configured}
      ["Merge approver\n\nrelease 0.8.5\n\nUsable"] -> {:ok, [vector(1)]}
    end)

    assert {:failed, :fact_embedding_unavailable} = FactIndex.fill()
    assert %{"current" => %{"index" => %{"state" => "failed"}}} = fact(bad_id)
    assert %{"current" => %{"index" => %{"state" => "ready"}}} = fact(good_id)
    assert :empty = FactIndex.fill()
  end

  test "revalidates candidate revisions after reranking" do
    {id, a} = register_fact("race")
    confirm_fact(id, a, nil)
    seed_vector(a, vector(1))
    b = correction(id, a, "B")

    expect(AIMock, :embed_query, fn "who" -> {:ok, vector(1)} end)

    expect(AIMock, :rerank, fn "who", ["Merge approver\n\nrelease 0.8.5\n\nA"] ->
      confirm_fact(id, b, a)
      seed_vector(b, vector(1))
      {:ok, [%{index: 0, score: 1.0}]}
    end)

    expect(AIMock, :rerank, fn "who", ["Merge approver\n\nrelease 0.8.5\n\nB"] ->
      {:ok, [%{index: 0, score: 1.0}]}
    end)

    assert [%{"revision_id" => ^b, "statement" => "B"}] = search("who")
  end

  test "returns index updating when synchronous inference exceeds the request budget" do
    {id, a} = register_fact("timeout")
    confirm_fact(id, a, nil)

    assert Keyword.fetch!(Application.fetch_env!(:rinto_pmo, FactIndex), :sync_ms) == 1_500

    expect(AIMock, :embed_documents, fn [_text] ->
      receive do
        :finish_embedding -> {:ok, [vector(1)]}
      end
    end)

    assert refusal!(call(All, "fact_search", %{"q" => "who"})) =~ "fact_index_updating"
    assert %{"current" => %{"index" => %{"state" => "pending"}}} = fact(id)
  end

  defp register_habit(input), do: mcp_result("habit_register", input)
  defp skill, do: mcp_result("habit_skill_read", %{})

  defp archive_habits(ids, skill_id \\ nil),
    do: mcp_result("habit_archive", %{ids: ids, skill_id: skill_id})

  defp confirm_habit(id) do
    post(shared(), "/api/v1/habits/#{id}/confirm", %{expected_content_seq: 1})
    |> json_response(200)
  end

  defp submit_skill(sources, name) do
    mcp_result("skill_submit", %{
      name: name,
      body: "Confirm exact coverage",
      sources: sources,
      request_id: name
    })["skill_id"]
  end

  defp label(name, value), do: mcp_result("label_create", %{name: name, value: value})["id"]
  defp fact_confirmation(id), do: "/api/v1/facts/#{id}/confirm"
  defp fact(id), do: (get(shared(), library("fact", id: id)) |> json_response(200))["detail"]

  defp register_fact(request_id, statement \\ "A") do
    %{"fact_id" => fact, "pending_revision_id" => revision} =
      mcp_result("fact_register", %{
        subject: "Merge approver",
        applies_to: "release 0.8.5",
        statement: statement,
        evidence: "Initial evidence",
        request_id: request_id
      })

    {fact, revision}
  end

  defp correction(id, base, statement) do
    mcp_result("fact_propose_correction", %{
      id: id,
      base_revision_id: base,
      statement: statement,
      evidence: "Proof for #{statement}",
      request_id: statement
    })["revision_id"]
  end

  defp confirm_fact(id, revision, expected) do
    post(shared(), fact_confirmation(id), %{
      revision_id: revision,
      expected_current_revision_id: expected
    })
    |> json_response(200)
  end

  defp search(query, label \\ nil), do: mcp_result("fact_search", %{q: query, label_id: label})

  defp mcp_result(tool, params) do
    assert {:ok, result} = call(All, tool, stringify(params))
    stringify(result)
  end

  defp stringify(value), do: value |> JSON.encode!() |> JSON.decode!()

  defp library(tab, params \\ []),
    do: "/api/v1/knowledge-library?" <> URI.encode_query([{:tab, tab} | params])

  defp recycle_and_dispatch(method, path), do: dispatch(shared(), @endpoint, method, path)

  defp expect_search(query, texts) do
    expect(AIMock, :embed_query, fn ^query -> {:ok, vector(1)} end)

    expect(AIMock, :rerank, fn ^query, ^texts ->
      {:ok, texts |> Enum.with_index() |> Enum.map(fn {_, i} -> %{index: i, score: 1.0} end)}
    end)
  end

  defp vector(first), do: [first * 1.0, 1.0 | List.duplicate(0.0, 1022)]

  defp seed_vector(revision, vector) do
    Repo.get!(FactRevision, revision)
    |> Ecto.Changeset.change(embedding: Pgvector.new(vector))
    |> Repo.update!()
  end

  defp shared, do: authenticate(build_conn())

  defp put_config(app, key, config) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, config)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(app, key, value)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
