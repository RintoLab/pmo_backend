defmodule RintoPMOWeb.V1.DocumentLibraryTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.{Documents, DocumentsMock, MCPCredentials, Repo}
  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.Requirements

  @library "/api/v1/documents/library"
  @candidates "/api/v1/documents/label-candidates"

  setup do
    stub_with(DocumentsMock, Documents)
    :ok
  end

  test "intersects real label bindings, literal latest title, phase, kind and pin before paging",
       %{conn: conn} do
    api = label("API")
    ui = label("UI")
    both = fixture("API% Alpha", 1, kind: :spec)
    either = fixture("API% Beta", 2, kind: :spec)
    neither = fixture("API% no label", 3, kind: :spec)
    wrong_title = fixture("APIx not a match", 4, kind: :spec)
    old_title = fixture("API% old revision", 5, kind: :spec)
    wrong_kind = fixture("API% RFC", 6, kind: :rfc)
    wrong_status = fixture("API% formal", 7, kind: :spec, status: :formal)
    pinned = fixture("API% pinned", 8, kind: :spec, pin: true)
    archived = fixture("API% archived", 9, kind: :spec)
    requirement_doc = fixture("API% requirement artifact", 10, kind: :spec)

    insert_revision_after(old_title, document: old_title.document, title: "Renamed")

    for rev <- [
          both,
          wrong_title,
          old_title,
          wrong_kind,
          wrong_status,
          pinned,
          archived,
          requirement_doc
        ],
        id <- [api.id, ui.id],
        do: bind(conn, rev.document_id, id)

    bind(conn, either.document_id, ui.id)
    assert {:ok, _} = Documents.archive_document(archived.document)
    move_to_requirement(requirement_doc.document)

    filters = %{status: "draft", pin: "false", name: " api% ", kind: "spec", limit: 1}
    ids = Enum.join([api.id, ui.id, api.id], ",")
    tagged = Map.put(filters, :label_ids, ids)

    assert page(conn, tagged) == {[either.document_id], 2}
    assert page(conn, Map.put(tagged, :offset, 1)) == {[both.document_id], 2}
    assert page(conn, Map.put(tagged, :offset, 2)) == {[], 2}
    assert page(conn, Map.put(tagged, :label_match, "all")) == {[both.document_id], 1}
    assert page(conn, filters) == {[neither.document_id], 3}

    unavailable = UUIDv7.generate()
    assert page(conn, Map.put(tagged, :label_ids, unavailable)) == {[], 0}

    assert page(conn, Map.put(tagged, :label_ids, "#{api.id},#{unavailable}")) ==
             {[both.document_id], 1}

    assert page(
             conn,
             Map.merge(tagged, %{label_ids: "#{api.id},#{unavailable}", label_match: "all"})
           ) ==
             {[], 0}
  end

  test "every order keeps pins ahead across pages, uses current revision fields and breaks ties by document ID",
       %{conn: conn} do
    pin_z = fixture("zebra", 5, pin: true)
    pin_a = fixture("Apple", 6, pin: true)
    a1 = fixture("apple", 2)
    a2 = fixture("Apple", 2)
    z = fixture("Zebra", 1)
    insert_revision_after(z, document: z.document, title: "Zebra", inserted_at: at(9))
    a1.document |> Ecto.Changeset.change(updated_at: at(15)) |> Repo.update!()
    [a_first, a_last] = Enum.sort([a1.document_id, a2.document_id])
    za = [z.document_id, a_first, a_last]
    az = [a_first, a_last, z.document_id]

    for {sort, expected} <- [
          {nil, [pin_a.document_id, pin_z.document_id | za]},
          {"revision_desc", [pin_a.document_id, pin_z.document_id | za]},
          {"revision_asc", [pin_z.document_id, pin_a.document_id | az]},
          {"title_asc", [pin_a.document_id, pin_z.document_id | az]},
          {"title_desc", [pin_z.document_id, pin_a.document_id | za]}
        ] do
      filters = if sort, do: %{sort: sort, limit: 2}, else: %{limit: 2}
      assert page(conn, filters) == {Enum.take(expected, 2), 5}
      assert page(conn, Map.put(filters, :offset, 2)) == {Enum.slice(expected, 2, 2), 5}
      assert page(conn, Map.put(filters, :offset, 4)) == {Enum.drop(expected, 4), 5}
    end
  end

  test "supports all five kinds and keeps applied distinct from draft and formal", %{conn: conn} do
    for kind <- [:general, :rfc, :spec, :plan, :task] do
      rev = fixture(Atom.to_string(kind), 1, kind: kind)
      assert page(conn, %{status: "draft", kind: kind}) == {[rev.document_id], 1}
    end

    formal = fixture("Formal task", 2, kind: :task, status: :formal)
    fixture("Applied task", 3, kind: :task, status: :applied)
    assert page(conn, %{status: "formal", kind: "task"}) == {[formal.document_id], 1}
    assert {_, 3} = page(conn, %{kind: "task"})
  end

  test "pin and unpin update the matching set, not just the order; project ownership is preserved",
       %{conn: conn} do
    rev = fixture("Library document", 1)
    id = rev.document_id
    project_id = rev.document.project_id
    other_project = insert(:project)
    assert page(conn, %{pin: "false", project: other_project.id}) == {[id], 1}
    assert page(conn, %{pin: "true"}) == {[], 0}

    assert %{"data" => %{"pin" => true, "project_id" => ^project_id}} =
             conn |> post(~p"/api/v1/documents/#{id}/pin") |> json_response(200)

    assert page(conn, %{pin: "false"}) == {[], 0}
    assert page(conn, %{pin: "true"}) == {[id], 1}

    assert %{"data" => %{"pin" => false, "project_id" => ^project_id}} =
             conn |> post(~p"/api/v1/documents/#{id}/unpin") |> json_response(200)

    assert page(conn, %{pin: "false"}) == {[id], 1}
  end

  test "candidates use only active independent bindings and allow no project or requirement override",
       %{conn: conn} do
    api = label("API")
    ui = label("UI")
    archived_only = label("archived only")
    requirement_only = label("requirement artifact only")
    requirement_label = label("requirement label only")
    unused = label("unbound")
    api_doc = fixture("API", 1)
    ui_doc = fixture("UI", 2)
    archived = fixture("Archived", 3)
    artifact = fixture("Artifact", 4)

    bind(conn, api_doc.document_id, api.id)
    bind(conn, ui_doc.document_id, api.id)
    bind(conn, ui_doc.document_id, ui.id)
    bind(conn, archived.document_id, archived_only.id)
    bind(conn, artifact.document_id, requirement_only.id)
    assert {:ok, _} = Documents.archive_document(archived.document)
    requirement = move_to_requirement(artifact.document)
    assert {:ok, _} = Requirements.bind_label(requirement.id, requirement_label.id)

    params = %{
      requirement_id: "all",
      project_id: archived.document.project_id,
      name: "no match",
      limit: 1
    }

    assert label_ids(conn, @candidates, params) == [api.id, ui.id]

    for label <- [archived_only, requirement_only, requirement_label, unused],
        do: assert(page(conn, %{label_ids: label.id, requirement_id: "all"}) == {[], 0})

    assert {ids, 2} = page(conn, %{requirement_id: requirement.id, project_id: params.project_id})
    assert Enum.sort(ids) == Enum.sort([api_doc.document_id, ui_doc.document_id])

    for id <- [archived.document_id, artifact.document_id, UUIDv7.generate()] do
      assert response(get(conn, ~p"/api/v1/documents/#{id}/labels"), 404)
      assert response(put(conn, ~p"/api/v1/documents/#{id}/labels/#{ui.id}", %{}), 404)
      assert response(delete(conn, ~p"/api/v1/documents/#{id}/labels/#{ui.id}"), 404)
    end
  end

  test "only the REST owner can read and maintain bindings; cleanup keeps bound labels", %{
    conn: conn,
    current_actor: owner
  } do
    api = label("API")
    rev = fixture("Document", 1)
    id = rev.document_id
    labels = ~p"/api/v1/documents/#{id}/labels"
    binding = ~p"/api/v1/documents/#{id}/labels/#{api.id}"
    agent = insert(:multica_agent)
    assert {:ok, _, token} = MCPCredentials.issue(owner, agent.id, ["tool:document_list"])

    for unauthorized <- [
          build_conn(),
          put_req_header(build_conn(), "authorization", "Bearer wrong"),
          put_req_header(build_conn(), "authorization", "Bearer #{token}")
        ] do
      for path <- [@library, @candidates, labels] do
        assert %{"error" => "unauthorized"} = unauthorized |> get(path) |> json_response(401)
      end

      assert response(put(unauthorized, binding, %{}), 401)
      assert response(delete(unauthorized, binding), 401)
    end

    assert label_ids(conn, labels) == []
    assert label_ids(conn, @candidates) == []
    assert response(put(conn, ~p"/api/v1/documents/#{id}/labels/#{UUIDv7.generate()}", %{}), 404)
    assert response(put(conn, ~p"/api/v1/documents/#{id}/labels/bad", %{}), 400)
    bind(conn, id, api.id)
    bind(conn, id, api.id)
    assert label_ids(conn, labels) == [api.id]
    assert label_ids(conn, @candidates) == [api.id]
    assert {:ok, %{labels: []}} = Labels.cleanup(true, api.id)
    assert response(delete(build_conn(), binding), 401)
    assert page(conn, %{label_ids: api.id}) == {[id], 1}

    for _ <- 1..2, do: assert(response(delete(conn, binding), 204) == "")

    assert page(conn, %{label_ids: api.id}) == {[], 0}
    assert label_ids(conn, @candidates) == []
    assert {:ok, %{labels: [^api]}} = Labels.cleanup(true, api.id)
  end

  test "rejects malformed filters instead of dropping them and broadening the list", %{conn: conn} do
    for {field, value} <- [
          pin: "yes",
          status: "applied",
          kind: "unknown",
          name: <<0>>,
          name: ["scope"],
          label_match: "xor",
          label_ids: "",
          label_ids: "bad",
          label_ids: String.duplicate("#{UUIDv7.generate()},", 50) <> UUIDv7.generate(),
          sort: "random",
          limit: 0,
          limit: 101,
          offset: -1,
          offset: 2_147_483_648
        ] do
      assert %{"details" => details} =
               conn |> get(@library, %{field => value}) |> json_response(400)

      assert Map.has_key?(details, Atom.to_string(field))
    end
  end

  defp fixture(title, day, attrs \\ []) do
    document = insert(:document, attrs)
    insert(:document_revision, document: document, title: title, inserted_at: at(day))
  end

  defp at(day), do: DateTime.add(~U[2026-01-01 00:00:00.000000Z], day, :day)

  defp label(value) do
    assert {:ok, label} = Labels.create("area", value)
    label
  end

  defp move_to_requirement(document) do
    requirement = insert(:requirement, project: document.project)
    document |> Ecto.Changeset.change(requirement_id: requirement.id) |> Repo.update!()
    requirement
  end

  defp bind(conn, document_id, label_id) do
    path = ~p"/api/v1/documents/#{document_id}/labels/#{label_id}"
    assert %{"data" => %{"id" => ^label_id}} = conn |> put(path, %{}) |> json_response(200)
  end

  defp label_ids(conn, path, params \\ %{}) do
    %{"data" => labels} = conn |> get(path, params) |> json_response(200)
    Enum.map(labels, & &1["id"])
  end

  defp page(conn, params) do
    %{"data" => rows, "total" => total} = conn |> get(@library, params) |> json_response(200)
    {Enum.map(rows, & &1["id"]), total}
  end
end
