defmodule RintoPMOWeb.V1.PropertyControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Properties.Input
  alias RintoPMO.Repo

  @path "/api/v1/properties"

  test "an empty key is not a label; append, bind, swap and reorder in place", %{conn: conn} do
    assert %{
             "data" =>
               %{
                 "id" => id,
                 "lock_version" => 1,
                 "options" => [],
                 "name" => "area",
                 "value_type" => "multi_select"
               } = empty
           } =
             post(conn, @path, %{name: "　Area "}) |> json_response(201)

    path = @path <> "/" <> id
    assert %{"data" => [^empty]} = get(conn, @path, %{name: "area"}) |> json_response(200)
    assert [] = get(conn, "/api/v1/labels") |> json_response(200)

    attrs = %{expected_lock_version: 1, options: [%{value: " Zebra "}, %{value: "Alpha"}]}

    assert %{"data" => %{"options" => [%{"id" => z}, %{"id" => a}], "lock_version" => 2}} =
             patch(conn, path, attrs) |> json_response(200)

    assert [
             %{"id" => ^z, "property_id" => ^id, "position" => 0, "value" => "zebra"},
             %{"id" => ^a, "position" => 1}
           ] = get(conn, "/api/v1/labels") |> json_response(200)

    doc = insert(:document_revision).document_id
    labels = "/api/v1/documents/#{doc}/labels"

    for label <- [z, a, a] do
      assert %{"data" => %{"id" => ^label, "property_id" => ^id, "position" => _}} =
               put(conn, labels <> "/" <> label, %{}) |> json_response(200)
    end

    edit = %{
      expected_lock_version: 2,
      name: "Platform",
      options: [
        %{id: a, value: "Zebra"},
        %{value: "Mobile"},
        %{id: z, value: "Alpha"}
      ]
    }

    assert %{"data" => %{"lock_version" => 3} = current} =
             patch(conn, path, edit) |> json_response(200)

    assert %{
             "data" => [
               %{"id" => ^a, "name" => "platform", "value" => "zebra", "position" => 0},
               %{"id" => ^z, "value" => "alpha", "position" => 2}
             ]
           } =
             get(conn, labels) |> json_response(200)

    # A full reconciliation timestamps both existing and new rows with the key.
    assert [_, _, _] = audit = label_audit(id)
    for row <- audit, do: assert([_, "platform", _, updated, updated] = row)

    assert %{"error" => "property_version_conflict", "details" => %{"current" => ^current}} =
             patch(conn, path, edit) |> json_response(409)

    for label <- [z, a, a], do: assert(response(delete(conn, labels <> "/" <> label), 204) == "")
    assert %{"data" => []} = get(conn, labels) |> json_response(200)
    assert %{"data" => ^current} = get(conn, path) |> json_response(200)
    assert response(put(conn, labels <> "/" <> a, %{}), 200)
  end

  test "invalid edits cannot drop, duplicate or move IDs, or advance the version", %{conn: conn} do
    {:ok, %{id: id, property_id: key}} = RintoPMO.PropertyFixture.label("One", "A")
    {:ok, other} = RintoPMO.PropertyFixture.label("Two", "A")
    path = @path <> "/" <> key
    original = get(conn, path) |> json_response(200)
    row = %{id: id, value: "A"}

    for {payload, code} <- [
          {%{}, "validation_error"},
          {%{name: nil}, "validation_error"},
          {%{options: nil}, "validation_error"},
          {%{options: []}, "incomplete_option_set"},
          {%{options: [%{value: "B"}]}, "incomplete_option_set"},
          {%{options: [row, %{row | value: "B"}]}, "validation_error"},
          {%{options: [row, %{value: " a"}]}, "validation_error"},
          {%{options: [%{row | id: other.id}]}, "property_option_mismatch"},
          {%{options: [%{row | id: UUIDv7.generate()}]}, "property_option_mismatch"},
          {%{options: [%{row | id: nil}]}, "validation_error"},
          {%{options: [Map.put(row, :position, 1)]}, "validation_error"},
          {%{name: "New", delete_option_ids: [id]}, "validation_error"},
          {%{action: "delete"}, "validation_error"}
        ] do
      attrs = Map.put(payload, :expected_lock_version, 1)
      assert %{"error" => ^code} = patch(conn, path, attrs) |> json_response(422)
      assert get(conn, path) |> json_response(200) == original
    end

    assert %{"error" => "property_name_conflict", "details" => %{}} =
             patch(conn, path, %{name: " two ", expected_lock_version: 1}) |> json_response(409)

    assert get(conn, path) |> json_response(200) == original

    assert %{"data" => %{"options" => [%{"id" => ^id}], "lock_version" => 2}} =
             patch(conn, path, %{name: "Only", expected_lock_version: 1}) |> json_response(200)
  end

  test "duplicate names use DB folding and failed create never adds options", %{conn: conn} do
    assert %{"data" => original} = post(conn, @path, %{name: "Area"}) |> json_response(201)

    assert %{"error" => "property_name_conflict", "details" => details} =
             post(conn, @path, %{name: " area ", options: [%{value: "never"}]})
             |> json_response(409)

    assert details == %{}
    assert %{"data" => [^original]} = get(conn, @path) |> json_response(200)
    assert [] == get(conn, "/api/v1/labels") |> json_response(200)
    assert {:error, :validation_error} = Input.create(%{"name" => <<255>>})
  end

  test "name conflict and lookup agree with the database locale", %{conn: conn} do
    assert %{"data" => original} = post(conn, @path, %{name: "İ"}) |> json_response(201)

    for other <- ["i", "i\u0307"] do
      %{rows: [[collision]]} = Repo.query!("SELECT lower('İ') = lower($1::text)", [other])
      lookup = get(conn, @path, %{name: other}) |> json_response(200)
      create = post(conn, @path, %{name: other})

      if collision do
        assert lookup == %{"data" => [original]}
        assert %{"error" => "property_name_conflict"} = json_response(create, 409)
      else
        assert lookup == %{"data" => []}
        assert %{"data" => %{"name" => ^other}} = json_response(create, 201)
      end
    end
  end

  test "POST and PATCH use the database's lower for option uniqueness, not Unicode downcase", %{
    conn: conn
  } do
    # Dotted capital I can fold to either i or i + combining dot, depending
    # on the database locale. Derive the expected result from this database.
    for other <- ["i", "i\u0307"] do
      %{rows: [[collision]]} = Repo.query!("SELECT lower('İ') = lower($1::text)", [other])
      %{rows: [[folded]]} = Repo.query!("SELECT lower('İ')")
      options = [%{value: "İ"}, %{value: other}]
      name = UUIDv7.generate()
      create = post(conn, @path, %{name: name, options: options})

      assert %{"data" => %{"id" => key} = before} =
               post(conn, @path, %{name: UUIDv7.generate()}) |> json_response(201)

      path = @path <> "/" <> key
      edit = patch(conn, path, %{expected_lock_version: 1, options: options})

      if collision do
        assert %{"error" => "validation_error"} = json_response(create, 422)
        assert %{"error" => "validation_error"} = json_response(edit, 422)
        assert %{"data" => []} = get(conn, @path, %{name: name}) |> json_response(200)
        assert %{"data" => ^before} = get(conn, path) |> json_response(200)
      else
        for {response, status} <- [{create, 201}, {edit, 200}] do
          assert %{"data" => %{"options" => [%{"value" => ^folded}, %{"value" => ^other}]}} =
                   json_response(response, status)
        end
      end
    end
  end

  test "POST applies the byte limit to the stored form", %{conn: conn} do
    name = String.duplicate("İ", 128)
    %{rows: [[stored]]} = Repo.query!("SELECT lower($1::text)", [name])

    if byte_size(stored) <= 128 do
      assert %{"data" => %{"name" => ^stored}} =
               post(conn, @path, %{name: name}) |> json_response(201)
    else
      assert %{"error" => "validation_error"} =
               post(conn, @path, %{name: name}) |> json_response(422)
    end
  end

  test "a name-only PATCH timestamps the cascade without touching unrelated labels", %{conn: conn} do
    {:ok, %{property_id: key}} = RintoPMO.PropertyFixture.label("Platform", "Web")
    {:ok, _} = RintoPMO.PropertyFixture.label("Platform", "Mobile")
    {:ok, %{property_id: other}} = RintoPMO.PropertyFixture.label("Other", "Desktop")
    before = label_audit(key)
    unrelated = label_audit(other)

    path = @path <> "/" <> key

    assert %{"data" => %{"lock_version" => 3}} =
             patch(conn, path, %{expected_lock_version: 2, name: " Channel "})
             |> json_response(200)

    renamed = label_audit(key)
    assert length(renamed) == 2

    for {[id, _, created, prev, _], row} <- Enum.zip(before, renamed) do
      assert [^id, "channel", ^created, updated, updated] = row
      assert DateTime.after?(updated, prev)
    end

    assert %{"error" => "property_name_conflict"} =
             patch(conn, path, %{expected_lock_version: 3, name: "Other"}) |> json_response(409)

    assert label_audit(key) == renamed

    assert %{"data" => %{"lock_version" => 4}} =
             patch(conn, path, %{expected_lock_version: 3, name: "CHANNEL"}) |> json_response(200)

    assert Enum.map(label_audit(key), &Enum.take(&1, 4)) == Enum.map(renamed, &Enum.take(&1, 4))
    assert label_audit(other) == unrelated
  end

  defp label_audit(key) do
    Repo.query!(
      """
      SELECT l.id, l.name, l.inserted_at, l.updated_at, p.updated_at
      FROM labels l JOIN properties p ON p.id = l.property_id
      WHERE p.id = $1 ORDER BY l.id
      """,
      [Ecto.UUID.dump!(key)]
    ).rows
  end

  test "a case-only rename updates the version, not the identity", %{conn: conn} do
    %{"data" => %{"id" => id}} = post(conn, @path, %{name: "Platform"}) |> json_response(201)

    assert %{"data" => %{"id" => ^id, "name" => "platform", "lock_version" => 2}} =
             patch(conn, @path <> "/" <> id, %{name: " Platform ", expected_lock_version: 1})
             |> json_response(200)
  end

  test "strict input and byte limits; no legacy writers or deletion routes", %{conn: conn} do
    assert response(get(build_conn(), @path), 401)
    assert response(get(conn, @path <> "/bad"), 400)
    assert response(get(conn, @path <> "/" <> UUIDv7.generate()), 404)

    for params <- [
          %{name: "\u00A0"},
          %{name: "a\0b"},
          %{name: String.duplicate("值", 43)},
          %{name: "x", options: [%{value: String.duplicate("值", 86)}]},
          %{name: "x", options: [%{value: "A"}, %{value: "a"}]},
          %{name: "x", options: [%{id: UUIDv7.generate(), value: "y"}]},
          %{name: "x", options: [nil]},
          %{name: "x", value_type: "text"},
          %{name: "x", archived: false}
        ] do
      assert %{"error" => "validation_error"} = post(conn, @path, params) |> json_response(422)
    end

    assert %{"data" => []} = get(conn, @path) |> json_response(200)

    assert response(
             post(conn, @path, %{
               name: String.duplicate("a", 128),
               options: [%{value: String.duplicate("b", 256)}]
             }),
             201
           )

    for {method, path} <- [
          {"POST", "/api/v1/labels"},
          {"POST", "/api/v1/labels/cleanup"},
          {"DELETE", @path <> "/id"},
          {"DELETE", @path <> "/id/options/id"}
        ] do
      assert :error =
               Phoenix.Router.route_info(RintoPMOWeb.Router, method, path, "www.example.com")
    end
  end
end
