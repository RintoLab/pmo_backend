defmodule RintoPMOWeb.V1.KnowledgeControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.AIMock
  alias RintoPMO.Knowledge.{FactIndex, FactLabel, FactRevision, Label, Labels}
  alias RintoPMO.Repo
  alias RintoPMOWeb.KnowledgeAPI

  test "H1, H2 and H6: registration, replay and the independent archive axis", %{
    current_actor: owner
  } do
    input = %{
      body: "Attach acceptance evidence to PRs.",
      reference: "SCENE-42",
      source: "RINTO-27",
      request_id: "h1"
    }

    assert %{"habit_id" => id, "confirmed" => false, "archived" => false} = register_habit(input)
    assert %{"habit_id" => ^id} = register_habit(input)

    conflict = post(shared(), "/api/v1/habits", %{input | body: "Other words"})
    assert %{"error" => "request_id_conflict"} = json_response(conflict, 409)

    invalid = post(shared(), "/api/v1/habits", Map.put(input, :confirmed_by, owner.id))
    assert %{"error" => "validation_error"} = json_response(invalid, 422)
    assert [%{"id" => ^id, "confirmed" => false}] = archive_habits([id, id])

    assert %{
             "body" => "Attach acceptance evidence to PRs.",
             "reference" => "SCENE-42",
             "registered_via" => %{"channel" => "http_api", "source" => "RINTO-27"},
             "archived_via" => %{"channel" => "http_api"},
             "archived" => true,
             "confirmed" => false
           } = get(shared(), "/api/v1/habits/#{id}") |> json_response(200)

    assert [%{"id" => ^id}] =
             get(shared(), "/api/v1/habits?archived=true&confirmed=false") |> json_response(200)
  end

  test "web confirmations and archive require ordinary API authentication", %{
    current_actor: actor
  } do
    actor_id = actor.id
    %{"habit_id" => habit} = register_habit(%{body: "规则", request_id: "http-confirm"})
    project = insert(:project).id
    {fact, revision} = register_fact(project, "http-confirm")

    habit_path = "/api/v1/habits/#{habit}/confirm"
    confirm_path = revision_url(project, fact, revision) <> "/confirm"
    archive_path = "/api/v1/projects/#{project}/facts/archive"

    actions = [
      {habit_path, %{expected_content_seq: 1}},
      {confirm_path, %{expected_current_revision_id: nil}},
      {archive_path, %{ids: [fact]}}
    ]

    assert %{"markdown" => "", "count" => 0} = skill()

    invalid = put_req_header(build_conn(), "authorization", "Bearer invalid")

    for {path, body} <- actions, conn <- [build_conn(), invalid] do
      assert %{"error" => "unauthorized"} = post(conn, path, body) |> json_response(401)
    end

    assert %{"markdown" => "", "count" => 0} = skill()

    assert %{"error" => "validation_error"} =
             post(shared(), habit_path, %{}) |> json_response(422)

    response = post(shared(), habit_path, %{expected_content_seq: 1})
    assert get_resp_header(response, "set-cookie") == []
    assert get_resp_header(response, "cache-control") == ["no-store"]

    assert %{"confirmed" => true, "confirmed_by" => ^actor_id, "confirmed_at" => confirmed_at} =
             json_response(response, 200)

    assert %{"confirmed_at" => ^confirmed_at} = confirm_habit(habit)
    assert %{"markdown" => "规则", "count" => 1, "byte_length" => 6} = skill()

    assert %{"error" => "validation_error"} =
             post(shared(), confirm_path, %{}) |> json_response(422)

    assert %{"current_revision_id" => ^revision, "confirmed_by" => ^actor_id} =
             confirm_fact(project, fact, revision, nil)

    assert [%{"id" => ^fact, "archived_by" => ^actor_id}] =
             post(shared(), archive_path, %{ids: [fact]}) |> json_response(200)

    assert get(shared(), "/api/v1/confirmation-session").status == 404
    assert post(shared(), "/api/v1/confirmation-session", %{}).status == 404
  end

  test "new confirmations and archives preserve legacy attribution", %{current_actor: actor} do
    %{"habit_id" => habit_id} = register_habit(%{body: "historical", request_id: "legacy"})
    project = insert(:project).id
    {fact_id, first_revision} = register_fact(project, "legacy")
    confirmed_at = DateTime.utc_now()

    Repo.get!(RintoPMO.Knowledge.Habit, habit_id)
    |> Ecto.Changeset.change(confirmed_at: confirmed_at, confirmed_by: actor.id)
    |> Repo.update!()

    confirm_fact(project, fact_id, first_revision, nil)

    Repo.get!(FactRevision, first_revision)
    |> Ecto.Changeset.change(confirmed_at: confirmed_at, confirmed_by: actor.id)
    |> Repo.update!()

    actor_id = actor.id
    assert %{"confirmed_by" => ^actor_id} = confirm_habit(habit_id)
    assert %{"confirmed_by" => ^actor_id} = confirm_fact(project, fact_id, first_revision, nil)
    second = correction(project, fact_id, first_revision, "B")
    assert %{"confirmed_by" => ^actor_id} = confirm_fact(project, fact_id, second, first_revision)

    audit = %{"channel" => "pmo_ui", "actor_id" => actor_id}

    Repo.get!(RintoPMO.Knowledge.Fact, fact_id)
    |> Ecto.Changeset.change(
      archived_at: confirmed_at,
      archived_by: actor_id,
      archived_via: audit
    )
    |> Repo.update!()

    assert [%{"archived_by" => ^actor_id, "archived_via" => ^audit}] =
             post(shared(), "/api/v1/projects/#{project}/facts/archive", %{ids: [fact_id]})
             |> json_response(200)

    assert %{"history" => [%{"id" => ^first_revision, "confirmed_by" => ^actor_id}]} =
             fact(project, fact_id)
  end

  test "H3 and H5: ordering, exclusion after archive and complete response budget" do
    %{"habit_id" => first} = register_habit(%{body: "first", request_id: "h1"})
    %{"habit_id" => second} = register_habit(%{body: "second\nwith \"quotes\"", request_id: "h2"})

    confirm_habit(second)
    confirm_habit(first)
    assert %{"markdown" => "second\nwith \"quotes\"\n\nfirst", "count" => 2} = skill()

    archive_habits([second])
    assert %{"markdown" => "first", "count" => 1} = skill()

    assert %{"archived" => true, "body" => "second\nwith \"quotes\""} =
             get(shared(), "/api/v1/habits/#{second}") |> json_response(200)

    confirm_habit(second)
    assert %{"markdown" => "first"} = skill()
    config = Application.fetch_env!(:rinto_pmo_web, KnowledgeAPI)
    put_config(:rinto_pmo_web, KnowledgeAPI, Keyword.put(config, :skill_client_bytes, 8))

    assert %{
             "error" => "skill_too_large",
             "details" => %{"available_bytes" => 8, "required_bytes" => required}
           } =
             get(shared(), "/api/v1/habits/temporary-skill") |> json_response(422)

    assert required > 8

    too_long = %{request_id: "limit", body: String.duplicate("x", config[:habit_body_bytes] + 1)}

    assert %{"error" => "validation_error"} =
             post(shared(), "/api/v1/habits", too_long) |> json_response(422)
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

      assert %{"error" => "validation_error"} =
               post(shared(), "/api/v1/habits", invalid) |> json_response(422)
    end
  end

  test "temporary skill accepts exactly 65536 serialized bytes but never truncates" do
    assert [skill_server_bytes: 65_536, skill_client_bytes: 65_536] =
             Application.fetch_env!(:rinto_pmo_web, KnowledgeAPI)
             |> Keyword.take([:skill_server_bytes, :skill_client_bytes])

    # Include the escaped separators and a five-digit placeholder for byte_length.
    envelope =
      JSON.encode!(%{count: 8, markdown: String.duplicate("\n\n", 7), byte_length: 65_000})
      |> byte_size()

    last = 65_536 - envelope - 7 * 8_192

    for {size, index} <- Enum.with_index(List.duplicate(8_192, 7) ++ [last]) do
      %{"habit_id" => id} =
        register_habit(%{body: String.duplicate("x", size), request_id: "b#{index}"})

      confirm_habit(id)
    end

    resp = get(shared(), "/api/v1/habits/temporary-skill")
    assert %{"count" => 8, "markdown" => body, "byte_length" => length} = json_response(resp, 200)
    assert length == byte_size(body)
    assert byte_size(resp.resp_body) == 65_536

    %{"habit_id" => id} = register_habit(%{body: "x", request_id: "overflow"})
    confirm_habit(id)

    assert %{
             "error" => "skill_too_large",
             "details" => %{"required_bytes" => 65_541, "available_bytes" => 65_536}
           } = get(shared(), "/api/v1/habits/temporary-skill") |> json_response(422)
  end

  test "legacy skill registration is idempotent and additive but is not approved coverage" do
    %{"habit_id" => first} =
      register_habit(%{body: "one", reference: "original reference", request_id: "s1"})

    %{"habit_id" => second} = register_habit(%{body: "two", request_id: "s2"})
    %{"habit_id" => unlinked} = register_habit(%{body: "three", request_id: "s3"})
    confirm_habit(first)
    confirm_habit(second)

    ref = "multica://workspace/test/skills/review"
    %{"skill_id" => skill_id} = record_skill(ref, "Review", [first, first])

    assert %{"skill_id" => ^skill_id} =
             record_skill(" " <> ref, "Ignored rename", [second, first])

    assert [%{"id" => ^skill_id}] = get(shared(), "/api/v1/skills") |> json_response(200)

    assert %{"error" => "validation_error"} =
             get(shared(), "/api/v1/skills?label_id=#{UUIDv7.generate()}") |> json_response(422)

    assert %{"count" => 2} = skill()

    assert %{"error" => "skill_source_conflict"} =
             post(shared(), "/api/v1/habits/archive", %{
               ids: [first, unlinked],
               skill_id: skill_id
             })
             |> json_response(409)

    assert %{"count" => 2} = skill()

    assert %{"error" => "skill_artifact_unverified"} =
             post(shared(), "/api/v1/skills/#{skill_id}/confirm", %{expected_content_seq: 1})
             |> json_response(409)

    assert %{"error" => "skill_source_conflict"} =
             post(shared(), "/api/v1/habits/archive", %{ids: [first, second], skill_id: skill_id})
             |> json_response(409)

    assert %{"count" => 2} = skill()

    assert %{"name" => "Review", "habits" => sources} =
             get(shared(), "/api/v1/skills/#{skill_id}") |> json_response(200)

    assert Enum.map(sources, & &1["id"]) |> Enum.sort() == Enum.sort([first, second])
    assert Enum.find(sources, &(&1["id"] == first))["reference"] == "original reference"

    assert %{"skills" => [%{"id" => ^skill_id}]} =
             get(shared(), "/api/v1/habits/#{first}") |> json_response(200)
  end

  test "the library lists all projects and filters only on direct fact bindings" do
    project = insert(:project)
    other_project = insert(:project)
    {unbound, _} = register_fact(project.id, "unbound")
    {bound, initial} = register_fact(other_project.id, "bound")
    confirm_fact(other_project.id, bound, initial, nil)
    correction(other_project.id, bound, initial, "second revision")

    label = Repo.insert!(%Label{name: "project", value: project.name})
    topic = Repo.insert!(%Label{name: "topic", value: "release"})
    %{"habit_id" => habit} = register_habit(%{body: "Habit only", request_id: "habit-only"})
    {:ok, %{id: habit_label_id}} = Labels.bind(:habit, habit, {:pair, "topic", "habit only"})

    for selected <- [label, topic] do
      Repo.insert!(%FactLabel{fact_id: bound, label_id: selected.id})
    end

    unbound_view = fact(project.id, unbound)
    bound_view = fact(other_project.id, bound)
    expected = Enum.sort_by([unbound_view, bound_view], & &1["id"])

    assert ^expected = get(shared(), "/api/v1/facts") |> json_response(200)

    assert [^unbound_view] =
             get(shared(), "/api/v1/projects/#{project.id}/facts") |> json_response(200)

    assert %{"error" => "not_found"} =
             get(shared(), fact_url(project.id, bound)) |> json_response(404)

    label_id = label.id

    assert [%{"id" => ^label_id, "name" => "project", "value" => value} | _] =
             get(shared(), "/api/v1/labels") |> json_response(200)

    assert value == project.name

    for id <- [label_id, topic.id] do
      assert [^bound_view] = get(shared(), "/api/v1/facts?label_id=#{id}") |> json_response(200)
    end

    for id <- [habit_label_id, UUIDv7.generate()] do
      assert [] = get(shared(), "/api/v1/facts?label_id=#{id}") |> json_response(200)
    end
  end

  test "archived facts keep their direct labels and protect them from label cleanup" do
    project = insert(:project).id
    {id, _} = register_fact(project, "archived-labelled")
    label = Repo.insert!(%Label{name: "topic", value: "archived fact only"})
    unused = Repo.insert!(%Label{name: "topic", value: "unbound"})
    Repo.insert!(%FactLabel{fact_id: id, label_id: label.id})

    assert [%{"id" => ^id}] =
             post(shared(), "/api/v1/projects/#{project}/facts/archive", %{ids: [id]})
             |> json_response(200)

    archived = fact(project, id)
    assert [^archived] = get(shared(), "/api/v1/facts?label_id=#{label.id}") |> json_response(200)

    unused_id = unused.id
    assert {:ok, %{labels: [%{id: ^unused_id}]}} = Labels.cleanup(false)
    assert {:ok, %{labels: [%{id: ^unused_id}]}} = Labels.cleanup(true)
    assert [^archived] = get(shared(), "/api/v1/facts?label_id=#{label.id}") |> json_response(200)
  end

  test "the fact library requires bearer auth and rejects invalid list selectors" do
    assert %{"error" => "unauthorized"} =
             get(build_conn(), "/api/v1/facts") |> json_response(401)

    for query <- ["label_id=invalid", "label_id=", "project_id=#{UUIDv7.generate()}"] do
      assert %{"error" => "validation_error"} =
               get(shared(), "/api/v1/facts?#{query}") |> json_response(422)
    end

    assert [] = get(shared(), "/api/v1/facts") |> json_response(200)
  end

  test "F1: search scopes recall to current, confirmed revisions in the selected project" do
    p = insert(:project).id
    q = insert(:project).id
    {fact_p, a} = register_fact(p, "p")
    {fact_q, q_revision} = register_fact(q, "q")
    confirm_fact(q, fact_q, q_revision, nil)
    seed_vector(q_revision, vector(1))
    assert [] = search(p, "Who gives the merge go-ahead?")

    assert %{"error" => "not_found"} =
             get(shared(), fact_url(p, fact_q)) |> json_response(404)

    confirm_fact(p, fact_p, a, nil)
    seed_vector(a, vector(2))
    expect_search("Who gives the merge go-ahead?", ["Merge approver\n\nrelease 0.8.5\n\nA"])

    assert [
             %{
               "fact_id" => ^fact_p,
               "revision_id" => ^a,
               "evidence" => %{"fact_id" => ^fact_p, "revision_id" => ^a}
             }
           ] =
             search(p, "Who gives the merge go-ahead?")

    assert %{"applies_to" => "release 0.8.5", "current" => %{"evidence" => "Initial evidence"}} =
             fact(p, fact_p)
  end

  test "F2: candidates are immutable, confirmation advances current and history retains evidence" do
    project = insert(:project).id
    {id, a} = register_fact(project, "facts")
    {^id, ^a} = register_fact(project, "facts")
    confirm_fact(project, id, a, nil)
    seed_vector(a, vector(1))

    b = correction(project, id, a, "B")
    assert ^b = correction(project, id, a, "B")

    assert %{"error" => "request_id_conflict"} =
             post(shared(), fact_url(project, id) <> "/corrections", %{
               base_revision_id: a,
               statement: "other",
               evidence: "proof",
               request_id: "B"
             })
             |> json_response(409)

    c = correction(project, id, a, "C")

    assert [%{"id" => ^id, "pending" => pending}] =
             get(shared(), "/api/v1/projects/#{project}/facts?state=pending")
             |> json_response(200)

    assert Enum.sort(Enum.map(pending, & &1["id"])) == Enum.sort([b, c])

    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nA"])
    assert [%{"revision_id" => ^a, "statement" => "A"}] = search(project, "who")

    assert %{"current_revision_id" => ^b, "confirmed_at" => confirmed_at} =
             confirm_fact(project, id, b, a)

    assert %{"confirmed_at" => ^confirmed_at} = confirm_fact(project, id, b, a)

    assert %{"error" => "fact_revision_conflict", "details" => %{"current_revision_id" => ^b}} =
             post(shared(), revision_url(project, id, c) <> "/confirm", %{
               expected_current_revision_id: a
             })
             |> json_response(409)

    assert %{
             "subject" => "Merge approver",
             "applies_to" => "release 0.8.5",
             "pending" => [],
             "current" => %{
               "id" => ^b,
               "statement" => "B",
               "evidence" => "Proof for B",
               "index" => %{"state" => "pending"}
             },
             "history" => history
           } = fact(project, id)

    assert Enum.any?(
             history,
             &match?(%{"id" => ^a, "evidence" => "Initial evidence", "state" => "historical"}, &1)
           )

    assert Enum.any?(history, &match?(%{"id" => ^c, "state" => "stale"}, &1))

    assert [] =
             get(shared(), "/api/v1/projects/#{project}/facts?state=pending")
             |> json_response(200)

    put_config(
      :rinto_pmo,
      FactIndex,
      Keyword.replace!(Application.fetch_env!(:rinto_pmo, FactIndex), :sync_rows, 0)
    )

    assert %{"error" => "fact_index_updating"} = search(project, "who", 503)
    # A late write to the former current revision has no impact on visibility.
    seed_vector(a, vector(2))
    assert %{"error" => "fact_index_updating"} = search(project, "who", 503)

    expect(AIMock, :embed_documents, fn ["Merge approver\n\nrelease 0.8.5\n\nB"] ->
      {:ok, [vector(1)]}
    end)

    assert :done = FactIndex.fill()
    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nB"])
    assert [%{"revision_id" => ^b}] = search(project, "who")
  end

  test "F1 archive: preserves history, project scoping and excludes the fact from search", %{
    current_actor: actor
  } do
    actor_id = actor.id
    p = insert(:project).id
    q = insert(:project).id
    {id, a} = register_fact(p, "archive")
    {other, other_revision} = register_fact(q, "other")
    confirm_fact(p, id, a, nil)
    confirm_fact(q, other, other_revision, nil)
    for revision <- [a, other_revision], do: seed_vector(revision, vector(1))
    b = correction(p, id, a, "B")
    path = "/api/v1/projects/#{p}/facts/archive"

    assert %{"error" => "not_found"} =
             post(shared(), path, %{ids: [id, other]}) |> json_response(404)

    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nA"])
    assert [%{"revision_id" => ^a}] = search(p, "who")

    assert [%{"id" => ^id, "archived_by" => ^actor_id, "archived_at" => archived_at}] =
             post(shared(), path, %{ids: [id, id]}) |> json_response(200)

    assert [%{"archived_at" => ^archived_at}] =
             post(shared(), path, %{ids: [id]}) |> json_response(200)

    assert [] = search(p, "who")

    assert %{"current" => %{"id" => ^a}, "history" => [%{"id" => ^b}], "archived_by" => ^actor_id} =
             fact(p, id)

    assert %{"error" => "fact_archived"} =
             post(shared(), revision_url(p, id, b) <> "/confirm", %{
               expected_current_revision_id: a
             })
             |> json_response(409)

    expect(AIMock, :embed_query, fn "who" -> {:error, :not_configured} end)
    assert %{"error" => "ai_unavailable"} = search(q, "who", 503)
    assert %{"current" => %{"id" => ^other_revision}} = fact(q, other)
    assert %{"count" => 0} = skill()
  end

  test "N5: a failed current index backs off, is visible, and can be retried directly" do
    p = insert(:project).id
    {id, a} = register_fact(p, "retry")
    confirm_fact(p, id, a, nil)

    expect(AIMock, :embed_documents, fn [_text] -> {:error, :not_configured} end)
    assert %{"error" => "ai_unavailable"} = search(p, "who", 503)

    assert %{
             "current" => %{
               "index" => %{"state" => "failed", "failures" => 1, "retry_at" => time}
             }
           } =
             fact(p, id)

    assert {:ok, retry_at, 0} = DateTime.from_iso8601(time)
    assert DateTime.diff(retry_at, DateTime.utc_now(), :second) in 28..30
    assert :empty = FactIndex.fill()
    assert %{"error" => "ai_unavailable"} = search(p, "who", 503)

    assert %{"state" => "pending"} =
             post(shared(), revision_url(p, id, a) <> "/retry-embedding", %{})
             |> json_response(200)

    expect(AIMock, :embed_documents, fn [_text] -> {:ok, [vector(1)]} end)
    expect_search("who", ["Merge approver\n\nrelease 0.8.5\n\nA"])
    assert [%{"revision_id" => ^a}] = search(p, "who")
  end

  test "fact retries double from 30 seconds and cap at 3600" do
    project = insert(:project).id
    {id, rev} = register_fact(project, "retry-cap")
    confirm_fact(project, id, rev, nil)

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
    project = insert(:project).id

    revisions =
      for i <- 1..3 do
        {id, rev} = register_fact(project, "sync-#{i}", "statement #{i}")
        confirm_fact(project, id, rev, nil)
        rev
      end

    # No inference mock should be touched with three missing rows.
    assert %{"error" => "fact_index_updating"} = search(project, "who", 503)
    seed_vector(hd(revisions), vector(1))

    expect(AIMock, :embed_documents, 2, fn [_] -> {:ok, [vector(1)]} end)
    expect(AIMock, :embed_query, fn "who" -> {:ok, vector(1)} end)

    expect(AIMock, :rerank, fn "who", texts ->
      assert length(texts) == 3
      {:ok, Enum.map(0..2, &%{index: &1, score: 1.0})}
    end)

    assert Enum.sort(Enum.map(search(project, "who"), & &1["revision_id"])) ==
             Enum.sort(revisions)
  end

  test "one failed revision does not prevent the worker from filling another" do
    project = insert(:project).id
    {bad_id, bad} = register_fact(project, "worker-failed", "Unembeddable")
    {good_id, good} = register_fact(project, "worker-ready", "Usable")
    confirm_fact(project, bad_id, bad, nil)
    confirm_fact(project, good_id, good, nil)

    expect(AIMock, :embed_documents, 2, fn
      ["Merge approver\n\nrelease 0.8.5\n\nUnembeddable"] -> {:error, :not_configured}
      ["Merge approver\n\nrelease 0.8.5\n\nUsable"] -> {:ok, [vector(1)]}
    end)

    assert {:failed, :fact_embedding_unavailable} = FactIndex.fill()
    assert %{"current" => %{"index" => %{"state" => "failed"}}} = fact(project, bad_id)
    assert %{"current" => %{"index" => %{"state" => "ready"}}} = fact(project, good_id)
    assert :empty = FactIndex.fill()
  end

  test "revalidates candidate revisions after reranking" do
    project = insert(:project).id
    {id, a} = register_fact(project, "race")
    confirm_fact(project, id, a, nil)
    seed_vector(a, vector(1))
    b = correction(project, id, a, "B")

    expect(AIMock, :embed_query, fn "who" -> {:ok, vector(1)} end)

    expect(AIMock, :rerank, fn "who", ["Merge approver\n\nrelease 0.8.5\n\nA"] ->
      confirm_fact(project, id, b, a)
      seed_vector(b, vector(1))
      {:ok, [%{index: 0, score: 1.0}]}
    end)

    expect(AIMock, :rerank, fn "who", ["Merge approver\n\nrelease 0.8.5\n\nB"] ->
      {:ok, [%{index: 0, score: 1.0}]}
    end)

    assert [%{"revision_id" => ^b, "statement" => "B"}] = search(project, "who")
  end

  test "returns index updating when synchronous inference exceeds the request budget" do
    project = insert(:project).id
    {id, a} = register_fact(project, "timeout")
    confirm_fact(project, id, a, nil)

    assert Keyword.fetch!(Application.fetch_env!(:rinto_pmo, FactIndex), :sync_ms) == 1_500

    expect(AIMock, :embed_documents, fn [_text] ->
      receive do
        :finish_embedding -> {:ok, [vector(1)]}
      end
    end)

    assert %{"error" => "fact_index_updating"} = search(project, "who", 503)
    assert %{"current" => %{"index" => %{"state" => "pending"}}} = fact(project, id)
  end

  defp register_habit(input), do: post(shared(), "/api/v1/habits", input) |> json_response(201)
  defp skill, do: get(shared(), "/api/v1/habits/temporary-skill") |> json_response(200)

  defp archive_habits(ids, skill_id \\ nil) do
    post(shared(), "/api/v1/habits/archive", %{ids: ids, skill_id: skill_id})
    |> json_response(200)
  end

  defp confirm_habit(id) do
    post(shared(), "/api/v1/habits/#{id}/confirm", %{expected_content_seq: 1})
    |> json_response(200)
  end

  defp record_skill(ref, name, habit_ids) do
    post(shared(), "/api/v1/skills", %{artifact_ref: ref, name: name, habit_ids: habit_ids})
    |> json_response(201)
  end

  defp fact_url(project, id), do: "/api/v1/projects/#{project}/facts/#{id}"
  defp revision_url(project, id, revision), do: fact_url(project, id) <> "/revisions/#{revision}"
  defp fact(project, id), do: get(shared(), fact_url(project, id)) |> json_response(200)

  defp register_fact(project, request_id, statement \\ "A") do
    response =
      post(shared(), "/api/v1/projects/#{project}/facts", %{
        subject: "Merge approver",
        applies_to: "release 0.8.5",
        statement: statement,
        evidence: "Initial evidence",
        request_id: request_id
      })

    %{"fact_id" => fact, "pending_revision_id" => revision} = json_response(response, 201)
    {fact, revision}
  end

  defp correction(project, id, base, statement) do
    response =
      post(shared(), fact_url(project, id) <> "/corrections", %{
        base_revision_id: base,
        statement: statement,
        evidence: "Proof for #{statement}",
        request_id: statement
      })

    %{"revision_id" => revision} = json_response(response, 201)
    revision
  end

  defp confirm_fact(project, id, revision, expected) do
    post(shared(), revision_url(project, id, revision) <> "/confirm", %{
      expected_current_revision_id: expected
    })
    |> json_response(200)
  end

  defp search(project, query, status \\ 200) do
    get(shared(), "/api/v1/projects/#{project}/facts/search?" <> URI.encode_query(q: query))
    |> json_response(status)
  end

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
