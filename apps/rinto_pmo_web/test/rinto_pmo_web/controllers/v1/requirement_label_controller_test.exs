defmodule RintoPMOWeb.V1.RequirementLabelControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.Repo
  alias RintoPMO.Requirements

  setup do
    project = insert(:project)
    {:ok, api} = Labels.create("area", "API")
    {:ok, ui} = Labels.create("area", "UI")
    %{project: project, api: api, ui: ui}
  end

  test "matches exact K/V sets at every level before taking pages", %{
    conn: conn,
    project: project,
    api: api,
    ui: ui
  } do
    root = fixture(project, "REF% root", 1, [api, ui])
    child = fixture(project, "REF% child", 2, [api], parent_id: root.id)
    leaf = fixture(project, "REF% leaf", 3, [api, ui], parent_id: child.id)
    unlabelled = fixture(project, "REF% no label", 4, [])
    fixture(project, "REF% bad priority", 5, [api, ui], priority: 2)
    fixture(project, "REF% bad status", 6, [api, ui], status: :analyzing)
    fixture(project, "REFX not a literal match", 7, [api, ui])
    fixture(project, "REF% archived", 8, [api, ui], archived_at: DateTime.utc_now())
    other = fixture(insert(:project), "REF% other project", 9, [ui])

    for {path, any} <- [
          {~p"/api/v1/requirements", [other.id, leaf.id, child.id, root.id]},
          {~p"/api/v1/projects/#{project.slug}/requirements", [leaf.id, child.id, root.id]}
        ] do
      filters = %{parent_id: "all", name: " ref% ", priority: 1, status: "waiting_analysis"}
      selected = Map.put(filters, :label_ids, Enum.join([api.id, ui.id, api.id], ","))

      for {mode, expected} <- [{"all", [leaf.id, root.id]}, {"any", any}] do
        page = Map.merge(selected, %{label_match: mode, limit: 1})

        for {id, offset} <- Enum.with_index(expected) do
          assert ids(conn, path, Map.put(page, :offset, offset)) == [id]
        end

        assert ids(conn, path, Map.put(page, :offset, length(expected))) == []
      end

      assert ids(conn, path, Map.merge(selected, %{parent_id: "none", label_match: "all"})) ==
               [root.id]

      assert ids(conn, path, Map.put(selected, :parent_id, root.id)) == [child.id]

      assert ids(conn, path, Map.merge(selected, %{label_ids: api.id, label_match: "all"})) ==
               [leaf.id, child.id, root.id]

      assert Enum.sort(ids(conn, path, Map.put(filters, :label_match, "all"))) ==
               Enum.sort([unlabelled.id | any])
    end
  end

  test "candidates are unique, readable in the requested list scope, and read-only", %{
    conn: conn,
    project: project,
    api: api,
    ui: ui
  } do
    {:ok, unrelated} = Labels.create("other area", "other project")
    {:ok, archived} = Labels.create("area", "archived requirement")
    {:ok, _unbound} = Labels.create("area", "unbound")
    root = fixture(project, "root", 1, [api])
    fixture(project, "child", 2, [api, ui], parent_id: root.id)
    fixture(project, "archived", 3, [archived], archived_at: DateTime.utc_now())
    other = fixture(insert(:project), "other", 4, [unrelated])
    path = ~p"/api/v1/projects/#{project.slug}/requirements/label-candidates"

    assert ids(conn, path, %{}) == [api.id, ui.id]
    assert ids(conn, path, %{parent_id: "none"}) == [api.id]
    assert ids(conn, path, %{parent_id: root.id}) == [api.id, ui.id]
    assert ids(conn, path, %{name: "unmatched", limit: 1}) == [api.id, ui.id]

    assert ids(conn, ~p"/api/v1/requirements/label-candidates", %{}) == [
             api.id,
             ui.id,
             unrelated.id
           ]

    assert_error_sent 404, fn -> get(conn, path, %{parent_id: other.id}) end
    assert ids(conn, ~p"/api/v1/requirements/#{root.id}/labels", %{}) == [api.id]
    assert response(get(build_conn(), path), 401)
  end

  test "bind/unbind uses the shared catalogue and cleanup keeps bound pairs", %{
    conn: conn,
    project: project,
    api: api
  } do
    requirement = fixture(project, "root", 1, [])
    archived = fixture(project, "archived", 2, [], archived_at: DateTime.utc_now())
    list = ~p"/api/v1/requirements/#{requirement.id}/labels"
    binding = ~p"/api/v1/requirements/#{requirement.id}/labels/#{api.id}"

    assert ids(conn, list, %{}) == []

    for _ <- 1..2 do
      assert %{"data" => %{"id" => id, "name" => "area", "value" => "API"}} =
               conn |> put(binding, %{}) |> json_response(200)

      assert id == api.id
    end

    assert ids(conn, list, %{}) == [api.id]
    assert {:ok, %{labels: []}} = Labels.cleanup(true, api.id)
    assert response(put(conn, ~p"/api/v1/requirements/#{archived.id}/labels/#{api.id}", %{}), 422)

    assert response(
             put(
               conn,
               ~p"/api/v1/requirements/#{requirement.id}/labels/#{UUIDv7.generate()}",
               %{}
             ),
             404
           )

    assert response(put(build_conn(), binding, %{}), 401)

    for _ <- 1..2, do: assert(response(delete(conn, binding), 204) == "")

    assert ids(conn, list, %{}) == []
    assert {:ok, %{labels: [^api]}} = Labels.cleanup(true, api.id)
  end

  test "rejects malformed list filters without silently broadening the selection", %{conn: conn} do
    for params <- [
          %{label_ids: "not-uuid"},
          %{label_match: "xor"},
          %{priority: "6"},
          %{status: "draft"},
          %{name: ["anything"]},
          %{name: <<0>>},
          %{limit: 101},
          %{limit: 1, offset: -1},
          %{offset: 1}
        ] do
      assert response(get(conn, ~p"/api/v1/requirements", params), 400)
    end
  end

  defp fixture(project, title, day, labels, attrs \\ []) do
    timestamp = DateTime.add(~U[2026-01-01 00:00:00.000000Z], day, :day)

    {archived_at, attrs} = Keyword.pop(attrs, :archived_at)
    defaults = [project: project, title: title, inserted_at: timestamp, priority: 1]
    requirement = insert(:requirement, Keyword.merge(defaults, attrs))

    for label <- labels,
        do: assert({:ok, ^label} = Requirements.bind_label(requirement.id, label.id))

    if archived_at do
      requirement |> Ecto.Changeset.change(archived_at: archived_at) |> Repo.update!()
    else
      requirement
    end
  end

  defp ids(conn, path, params) do
    conn |> get(path, params) |> json_response(200) |> Map.fetch!("data") |> Enum.map(& &1["id"])
  end
end
