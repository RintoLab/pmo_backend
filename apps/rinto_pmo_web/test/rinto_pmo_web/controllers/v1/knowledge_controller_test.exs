defmodule RintoPMOWeb.V1.KnowledgeControllerTest do
  use RintoPMOWeb.MCPHelpers, async: false

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias FastestMCP.Transport.Serializer
  alias RintoPMO.AIMock
  alias RintoPMO.Knowledge.{FactIndex, FactRevision, Facts, HabitManagement, Labels, Skills}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Repo
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  test "Habit registration is idempotent and Web projects the independent archive and confirmation axes",
       %{current_actor: agent} do
    input = %{
      body: "Attach acceptance evidence to PRs.",
      reference: "SCENE-42",
      source: "RINTO-27",
      request_id: "h1"
    }

    assert %{"habit_id" => id, "confirmed" => false, "archived" => false} =
             register_habit(agent, input)

    assert %{"habit_id" => ^id} = register_habit(agent, input)

    assert {:error, :request_id_conflict} =
             LegacyKnowledgeFixture.register(
               HabitManagement,
               Map.put_new(%{input | body: "Other words"}, :reference, nil),
               audit(agent)
             )

    assert [%{"id" => ^id, "confirmed" => false}] = archive_habits(agent, [id, id])

    creator = agent.id

    assert {:ok, row} = HabitManagement.show(id)

    assert %{
             "actor_id" => ^creator,
             "body" => "Attach acceptance evidence to PRs.",
             "reference" => "SCENE-42",
             "registered_via" => %{"channel" => "mcp", "source" => "RINTO-27"},
             "archived_via" => %{"channel" => "mcp"},
             "archived" => true,
             "confirmed" => false
           } = stringify(row)

    assert %{"error" => "not_found"} =
             get(shared(), library("habit", id: id)) |> json_response(404)

    assert %{"records" => []} =
             get(shared(), library("habit", archived: true, confirmed: false))
             |> json_response(200)
  end

  test "all three Web confirmations require authenticated, explicit versions", %{
    human_actor: human,
    current_actor: agent
  } do
    human_id = human.id
    %{"habit_id" => habit} = register_habit(agent, %{body: "规则", request_id: "http-confirm"})
    {fact, revision} = register_fact("http-confirm")
    skill = submit_skill(agent, [], "Web confirmation")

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

    assert confirm_fact(fact, revision, nil) ==
             %{"fact_id" => fact, "revision_id" => revision, "status" => "already_processed"}

    assert Repo.get!(FactRevision, revision).reviewed_by == human_id

    assert %{"markdown" => "规则", "count" => 1, "byte_length" => 6} = skill()
  end

  test "live revision approval and new decisions do not depend on publishing MCP", %{
    current_actor: agent
  } do
    audit = %{actor_id: agent.id, channel: "mcp"}

    assert {:ok, %{"fact_id" => id, "pending_revision_id" => rev}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "Topic", statement: "A", request_id: "v2-http"},
               audit
             )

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

    assert %{"classification" => "rejected", "reviewable" => false, "pending_revision_id" => nil} =
             get(shared(), approval) |> json_response(200)

    assert %{"error" => "fact_revision_conflict", "details" => details} =
             post(shared(), fact_confirmation(id), %{
               revision_id: rev,
               expected_current_revision_id: nil
             })
             |> json_response(409)

    assert details == %{}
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

  test "habit consumption follows confirmation order and excludes archived entries", %{
    current_actor: agent
  } do
    %{"habit_id" => first} = register_habit(agent, %{body: "first", request_id: "h1"})

    %{"habit_id" => second} =
      register_habit(agent, %{body: "second\nwith \"quotes\"", request_id: "h2"})

    confirm_habit(second)
    confirm_habit(first)
    assert %{"markdown" => "second\nwith \"quotes\"\n\nfirst", "count" => 2} = skill()

    archive_habits(agent, [second])
    assert %{"markdown" => "first", "count" => 1} = skill()

    assert {:ok, %{archived: true, body: "second\nwith \"quotes\""}} =
             HabitManagement.show(second)

    assert %{"error" => "not_found"} =
             get(shared(), library("habit", id: second)) |> json_response(404)

    confirm_habit(second)
    assert %{"markdown" => "first"} = skill()
  end

  test "Habit reads accept an exact encoded budget and never truncates subsequent results", %{
    current_actor: agent
  } do
    for index <- 1..3 do
      %{"habit_id" => id} =
        register_habit(agent, %{body: String.duplicate("x", 8_192), request_id: "b#{index}"})

      confirm_habit(id)
    end

    assert {:ok, [_, _, _] = result} = call(All, "habit-list", %{})
    budget = result |> Serializer.tool_result() |> JSON.encode_to_iodata!() |> IO.iodata_length()

    config = Application.fetch_env!(:rinto_pmo_web, KnowledgeAPI)
    put_config(:rinto_pmo_web, KnowledgeAPI, Keyword.put(config, :skill_client_bytes, budget))
    assert {:ok, ^result} = call(All, "habit-list", %{})

    %{"habit_id" => overflow} = register_habit(agent, %{body: "x", request_id: "overflow"})
    confirm_habit(overflow)
    error = refusal!(call(All, "habit-list", %{}))
    assert error =~ "knowledge_result_too_large"
    assert error =~ "available_bytes: #{budget}"
  end

  test "batch archiving requires approved, complete coverage and keeps provenance", %{
    current_actor: agent
  } do
    %{"habit_id" => habit} =
      register_habit(agent, %{body: "one", reference: "source", request_id: "s1"})

    %{"habit_id" => other} = register_habit(agent, %{body: "two", request_id: "s2"})
    confirm_habit(habit)
    confirm_habit(other)

    skill =
      submit_skill(agent, [%{habit_id: habit, content_seq: 1, fully_covered: true}], "Coverage")

    assert ^skill =
             submit_skill(
               agent,
               [%{habit_id: habit, content_seq: 1, fully_covered: true}],
               "Coverage"
             )

    assert {:error, :skill_source_conflict} =
             HabitManagement.archive(%{ids: [habit], skill_id: skill}, audit(agent))

    assert %{"status" => "confirmed"} =
             post(shared(), "/api/v1/skills/#{skill}/confirm", %{expected_content_seq: 1})
             |> json_response(200)

    assert {:error, :skill_source_conflict} =
             HabitManagement.archive(%{ids: [habit, other], skill_id: skill}, audit(agent))

    assert %{"count" => 2} = skill()
    assert [%{"id" => ^habit}] = archive_habits(agent, [habit], skill)
    assert %{"count" => 1} = skill()

    assert %{"detail" => %{"approved" => true, "sources" => [%{"habit_id" => ^habit}]}} =
             get(shared(), library("skill", id: skill)) |> json_response(200)

    assert {:ok, %{skills: [%{id: ^skill}], reference: "source"}} = HabitManagement.show(habit)

    assert %{"error" => "not_found"} =
             get(shared(), library("habit", id: habit)) |> json_response(404)
  end

  test "fact library filters only by direct labels and validates selectors", %{
    current_actor: agent
  } do
    {unbound, _} = register_fact("unbound")
    {bound, _} = register_fact("bound")
    label = label("project", "release")

    %{"habit_id" => habit} =
      register_habit(agent, %{body: "Habit only", request_id: "habit-only"})

    habit_label = label("topic", "habit only")

    mcp_result("habit-bind_label", %{id: habit, label_id: habit_label})
    mcp_result("fact-bind_label", %{id: bound, label_id: label})

    assert %{"records" => []} = get(shared(), library("fact")) |> json_response(200)

    projection = [projection: "management"]

    assert %{"records" => records} =
             get(shared(), library("fact", projection)) |> json_response(200)

    assert Enum.map(records, & &1["id"]) == Enum.sort([unbound, bound])

    assert %{"records" => [%{"id" => ^bound}]} =
             get(shared(), library("fact", projection ++ [label_id: label])) |> json_response(200)

    for id <- [habit_label, UUIDv7.generate()] do
      assert %{"records" => []} =
               get(shared(), library("fact", projection ++ [label_id: id])) |> json_response(200)
    end

    assert %{"error" => "unauthorized"} = get(build_conn(), library("fact")) |> json_response(401)

    for params <- [[label_id: "invalid"], [project_id: UUIDv7.generate()]] do
      assert %{"error" => "validation_error"} =
               get(shared(), library("fact", params)) |> json_response(422)
    end
  end

  test "archived facts retain direct labels alongside unused catalogue items", %{
    current_actor: agent
  } do
    {id, _} = register_fact("archived-labelled")
    label = label("topic", "archived fact only")
    unused = label("topic", "unbound")
    mcp_result("fact-bind_label", %{id: id, label_id: label})
    assert [%{"id" => ^id}] = archive_facts(agent, [id])

    assert {:ok, [%{id: ^label}]} = Labels.list_for(:fact, id)

    assert %{"records" => []} =
             get(shared(), library("fact", label_id: label)) |> json_response(200)

    assert mcp_result("label-list", %{}) ==
             %{"topic" => %{"archived fact only" => label, "unbound" => unused}}

    rows = Labels.list("topic", nil)

    assert [
             %{
               id: ^label,
               name: "topic",
               value: "archived fact only",
               property_id: key,
               position: 0
             },
             %{id: ^unused, name: "topic", value: "unbound", property_id: key, position: 1}
           ] = rows

    expected = stringify(rows)
    assert get(shared(), "/api/v1/labels?k=topic") |> json_response(200) == expected

    assert %{"records" => [], "labels" => ^expected} =
             get(shared(), library("fact", label_id: label)) |> json_response(200)
  end

  test "fact search limits recall to directly labeled current confirmed revisions" do
    label = label("topic", "merge")
    {bound, a} = register_fact("bound")
    {unbound, b} = register_fact("unbound")
    confirm_fact(unbound, b, nil)
    seed_vector(b, vector(1))
    mcp_result("fact-bind_label", %{id: bound, label_id: label})
    assert [] = search("who", label)

    confirm_fact(bound, a, nil)
    seed_vector(a, vector(2))
    expect_search("who")

    assert [
             %{
               "fact_id" => ^bound,
               "revision_id" => ^a,
               "evidence" => %{"fact_id" => ^bound, "revision_id" => ^a}
             }
           ] = search("who", label)

    assert %{"current" => %{"statement" => current_statement}} = fact(bound)
    assert current_statement =~ "release 0.8.5" and current_statement =~ "Initial evidence"
  end

  test "immutable fact candidates retain evidence and confirmation advances only the expected revision" do
    {id, a} = register_fact("facts")
    assert {^id, ^a} = register_fact("facts")
    confirm_fact(id, a, nil)
    seed_vector(a, vector(1))

    b = correction(id, a, "B")
    assert ^b = correction(id, a, "B")

    assert {:error, :request_id_conflict} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{
                 id: id,
                 base_revision_id: a,
                 statement: "other",
                 evidence: "proof",
                 request_id: "B"
               },
               legacy_audit()
             )

    c = correction(id, a, "C")

    assert %{"pending" => pending} = fact(id)
    assert [%{"id" => ^c}] = pending

    expect_search("who")
    assert [%{"revision_id" => ^a, "statement" => a_text}] = search("who")
    assert a_text =~ "A"

    assert %{
             "error" => "fact_revision_conflict",
             "details" => details
           } =
             post(shared(), fact_confirmation(id), %{
               revision_id: b,
               expected_current_revision_id: a
             })
             |> json_response(409)

    assert details == %{}

    assert %{"current_revision_id" => ^a, "pending_revision_id" => ^c} =
             get(shared(), "/api/v1/facts/#{id}/revisions/#{c}/approval") |> json_response(200)

    assert confirm_fact(id, c, a) == %{
             "fact_id" => id,
             "revision_id" => c,
             "status" => "confirmed"
           }

    reviewed_at = Repo.get!(FactRevision, c).reviewed_at
    assert reviewed_at

    assert confirm_fact(id, c, a) ==
             %{"fact_id" => id, "revision_id" => c, "status" => "already_processed"}

    assert Repo.get!(FactRevision, c).reviewed_at == reviewed_at

    assert %{
             "pending" => [],
             "current" => %{
               "id" => ^c,
               "statement" => c_text,
               "index" => %{"state" => "pending"}
             },
             "history" => history
           } = fact(id)

    assert c_text =~ "C" and c_text =~ "Proof for C"

    assert Enum.any?(
             history,
             fn h ->
               h["id"] == a and h["state"] == "historical" and
                 h["statement"] =~ "Initial evidence"
             end
           )

    assert Enum.any?(history, &match?(%{"id" => ^b, "state" => "stale"}, &1))

    put_config(
      :rinto_pmo,
      FactIndex,
      Keyword.replace!(Application.fetch_env!(:rinto_pmo, FactIndex), :sync_rows, 0)
    )

    assert {:error, :fact_index_updating} = Facts.search(%{q: "who", limit: 10, label_id: nil})
    seed_vector(a, vector(2))
    assert {:error, :fact_index_updating} = Facts.search(%{q: "who", limit: 10, label_id: nil})

    seed_vector(c, vector(1))
    expect_search("who")
    assert [%{"revision_id" => ^c}] = search("who")
  end

  test "fact batch archive is atomic, records the actor once and keeps revisions", %{
    current_actor: agent
  } do
    {id, a} = register_fact("archive")
    confirm_fact(id, a, nil)
    seed_vector(a, vector(1))
    b = correction(id, a, "B")

    assert {:error, :not_found} = Facts.archive(%{ids: [id, UUIDv7.generate()]}, audit(agent))
    expect_search("who")
    assert [%{"revision_id" => ^a}] = search("who")

    actor = agent.id

    assert [%{"id" => ^id, "archived_by" => ^actor, "archived_at" => at}] =
             archive_facts(agent, [id, id])

    assert [%{"archived_at" => ^at}] = archive_facts(agent, [id])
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

  test "N5: a failed current chunk index surfaces ai_unavailable and recovers once filled" do
    {id, a} = register_fact("retry")
    confirm_fact(id, a, nil)
    phys = Repo.get!(FactRevision, a).document_revision_id
    profile = RintoPMO.Documents.ChunkIndex.profile()

    expect(AIMock, :embed_documents, fn _ -> {:error, :not_configured} end)

    assert {:error, :not_configured} =
             RintoPMO.Documents.ChunkIndexWorker.perform(%Oban.Job{
               args: %{"revision_id" => phys, "index_profile" => profile}
             })

    assert {:error, :ai_unavailable, %{stage: :fact_embedding}} =
             Facts.search(%{q: "who", limit: 10, label_id: nil})

    assert :empty = FactIndex.fill()

    assert :ok =
             RintoPMO.Documents.ChunkIndex.fill(phys, profile, fn texts ->
               {:ok, Enum.map(texts, fn _ -> vector(1) end)}
             end)

    expect_search("who")
    assert [%{"revision_id" => ^a}] = search("who")
  end

  test "retired legacy FactIndex.fill is a no-op while dedicated ChunkIndexWorker marks failed states" do
    {id, rev} = register_fact("retry-cap")
    confirm_fact(id, rev, nil)
    phys = Repo.get!(FactRevision, rev).document_revision_id
    profile = RintoPMO.Documents.ChunkIndex.profile()

    assert :empty = FactIndex.fill()
    expect(AIMock, :embed_documents, fn _ -> {:error, :not_configured} end)

    assert {:error, :not_configured} =
             RintoPMO.Documents.ChunkIndexWorker.perform(%Oban.Job{
               args: %{"revision_id" => phys, "index_profile" => profile}
             })

    assert %{state: :failed} =
             Repo.get_by!(RintoPMO.Documents.ChunkIndexState,
               revision_id: phys,
               index_profile: profile
             )
  end

  test "fact search never backfills chunks synchronously and serves all ready rows once indexed" do
    revisions =
      for i <- 1..3 do
        {id, rev} = register_fact("sync-#{i}", "statement #{i}")
        confirm_fact(id, rev, nil)
        rev
      end

    assert {:error, :fact_index_updating} = Facts.search(%{q: "who", limit: 10, label_id: nil})
    Enum.each(revisions, &seed_vector(&1, vector(1)))

    expect(AIMock, :embed_query, fn "who" -> {:ok, vector(1)} end)

    expect(AIMock, :rerank, fn "who", texts ->
      assert length(texts) == 3
      {:ok, Enum.map(0..2, &%{index: &1, score: 1.0})}
    end)

    assert Enum.sort(Enum.map(search("who"), & &1["revision_id"])) ==
             Enum.sort(revisions)
  end

  test "one failed revision does not prevent ChunkIndex from filling another" do
    {bad_id, bad} = register_fact("worker-failed", "Unembeddable")
    {good_id, good} = register_fact("worker-ready", "Usable")
    confirm_fact(bad_id, bad, nil)
    confirm_fact(good_id, good, nil)
    profile = RintoPMO.Documents.ChunkIndex.profile()
    bad_phys = Repo.get!(FactRevision, bad).document_revision_id
    good_phys = Repo.get!(FactRevision, good).document_revision_id

    expect(AIMock, :embed_documents, fn _ -> {:error, :not_configured} end)

    assert {:error, :not_configured} =
             RintoPMO.Documents.ChunkIndexWorker.perform(%Oban.Job{
               args: %{"revision_id" => bad_phys, "index_profile" => profile}
             })

    assert :ok =
             RintoPMO.Documents.ChunkIndex.fill(good_phys, profile, fn texts ->
               {:ok, Enum.map(texts, fn _ -> vector(1) end)}
             end)

    assert %{state: :failed} =
             Repo.get_by!(RintoPMO.Documents.ChunkIndexState,
               revision_id: bad_phys,
               index_profile: profile
             )

    assert %{state: :ready} =
             Repo.get_by!(RintoPMO.Documents.ChunkIndexState,
               revision_id: good_phys,
               index_profile: profile
             )
  end

  test "revalidates candidate revisions after reranking" do
    {id, a} = register_fact("race")
    confirm_fact(id, a, nil)
    seed_vector(a, vector(1))
    b = correction(id, a, "B")

    expect(AIMock, :embed_query, fn "who" -> {:ok, vector(1)} end)

    expect(AIMock, :rerank, fn "who", texts ->
      assert Enum.any?(texts, &String.contains?(&1, "A"))
      confirm_fact(id, b, a)
      seed_vector(b, vector(1))
      {:ok, Enum.with_index(texts, fn _, i -> %{index: i, score: 1.0} end)}
    end)

    expect(AIMock, :rerank, fn "who", texts ->
      assert Enum.any?(texts, &String.contains?(&1, "B"))
      {:ok, Enum.with_index(texts, fn _, i -> %{index: i, score: 1.0} end)}
    end)

    assert [%{"revision_id" => ^b, "statement" => b_text}] = search("who")
    assert b_text =~ "B"
  end

  test "returns index updating when dedicated chunks are not yet indexed" do
    {id, a} = register_fact("timeout")
    confirm_fact(id, a, nil)

    assert Keyword.fetch!(Application.fetch_env!(:rinto_pmo, FactIndex), :sync_ms) == 1_500
    assert {:error, :fact_index_updating} = Facts.search(%{q: "who", limit: 10, label_id: nil})
    assert %{"current" => %{"index" => %{"state" => "pending"}}} = fact(id)
  end

  defp audit(agent), do: %{actor_id: agent.id, channel: "mcp"}

  defp register_habit(agent, input) do
    assert {:ok, habit} =
             LegacyKnowledgeFixture.register(
               HabitManagement,
               Map.merge(%{reference: nil, source: nil}, input),
               audit(agent)
             )

    habit
  end

  defp skill do
    assert {:ok, result} = HabitManagement.temporary_skill(nil, nil)
    stringify(result)
  end

  defp archive_habits(agent, ids, skill_id \\ nil) do
    assert {:ok, rows} =
             HabitManagement.archive(%{ids: Enum.uniq(ids), skill_id: skill_id}, audit(agent))

    stringify(rows)
  end

  defp archive_facts(agent, ids) do
    assert {:ok, rows} = Facts.archive(%{ids: Enum.uniq(ids)}, audit(agent))
    stringify(rows)
  end

  defp confirm_habit(id) do
    post(shared(), "/api/v1/habits/#{id}/confirm", %{expected_content_seq: 1})
    |> json_response(200)
  end

  defp submit_skill(agent, sources, name) do
    assert {:ok, %{"skill_id" => id}} =
             Skills.submit(
               %{name: name, body: "Confirm exact coverage", sources: sources, request_id: name},
               audit(agent)
             )

    id
  end

  defp label(name, value) do
    {:ok, label} = RintoPMO.PropertyFixture.label(name, value)
    label.id
  end

  defp fact_confirmation(id), do: "/api/v1/facts/#{id}/confirm"

  defp fact(id) do
    # Inspect stored audit and index state independently of the public
    # effective projection, which must no longer include candidate history.
    assert {:ok, value} = Facts.management_show(%{id: id})
    stringify(value)
  end

  defp register_fact(request_id, statement \\ "A") do
    assert {:ok, %{"fact_id" => fact, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{
                 subject: "Merge approver",
                 applies_to: "release 0.8.5",
                 statement: statement,
                 evidence: "Initial evidence",
                 request_id: request_id
               },
               legacy_audit()
             )

    {fact, revision}
  end

  defp correction(id, base, statement) do
    assert {:ok, %{"revision_id" => revision}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{
                 id: id,
                 base_revision_id: base,
                 statement: statement,
                 evidence: "Proof for #{statement}",
                 request_id: statement
               },
               legacy_audit()
             )

    revision
  end

  defp confirm_fact(id, revision, expected) do
    post(shared(), fact_confirmation(id), %{
      revision_id: revision,
      expected_current_revision_id: expected
    })
    |> json_response(200)
  end

  defp search(query, label \\ nil) do
    assert {:ok, rows} = Facts.search(%{q: query, label_id: label, limit: 10})
    stringify(rows)
  end

  defp mcp_result(tool, params) do
    assert {:ok, result} = call(All, tool, stringify(params))
    stringify(result)
  end

  defp stringify(value), do: value |> JSON.encode!() |> JSON.decode!()

  defp library(tab, params \\ []),
    do: "/api/v1/knowledge-library?" <> URI.encode_query([{:tab, tab} | params])

  defp recycle_and_dispatch(method, path), do: dispatch(shared(), @endpoint, method, path)

  defp expect_search(query) do
    expect(AIMock, :embed_query, fn ^query -> {:ok, vector(1)} end)

    expect(AIMock, :rerank, fn ^query, texts ->
      {:ok, texts |> Enum.with_index() |> Enum.map(fn {_, i} -> %{index: i, score: 1.0} end)}
    end)
  end

  defp vector(first), do: [first * 1.0, 1.0 | List.duplicate(0.0, 1022)]

  defp seed_vector(revision, vector) do
    phys = Repo.get!(FactRevision, revision).document_revision_id
    profile = RintoPMO.Documents.ChunkIndex.profile()

    Repo.update_all(
      from(c in RintoPMO.Documents.Chunk,
        where: c.revision_id == ^phys and c.index_profile == ^profile
      ),
      set: [embedding: Pgvector.new(vector)]
    )

    Repo.update_all(
      from(s in RintoPMO.Documents.ChunkIndexState,
        where: s.revision_id == ^phys and s.index_profile == ^profile
      ),
      set: [state: :ready]
    )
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
