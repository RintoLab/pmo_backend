defmodule RintoPMOWeb.V1.HabitLabelsTest do
  use RintoPMOWeb.ConnCase, async: true

  test "binds existing or new labels additively, filters habits, and unbinds without deletion" do
    first = register("first")
    second = register("second")
    first_labels = "/api/v1/habits/#{first}/labels"
    second_labels = "/api/v1/habits/#{second}/labels"

    assert [] = get(shared(), first_labels) |> json_response(200)

    assert %{"id" => label_id, "name" => "project", "value" => "PMO"} =
             project =
             post(shared(), first_labels, %{name: " project ", value: "PMO "})
             |> json_response(200)

    assert ^project = post(shared(), first_labels, %{label_id: label_id}) |> json_response(200)

    assert ^project =
             post(shared(), second_labels, %{name: "project", value: "PMO"})
             |> json_response(200)

    assert %{"id" => topic_id} =
             topic =
             post(shared(), first_labels, %{name: "topic", value: "review"}) |> json_response(200)

    assert [^project, ^topic] = get(shared(), "/api/v1/labels") |> json_response(200)
    assert [^project, ^topic] = get(shared(), first_labels) |> json_response(200)
    assert [^project] = get(shared(), second_labels) |> json_response(200)

    assert %{"confirmed" => true} =
             post(shared(), "/api/v1/habits/#{first}/confirm", %{expected_content_seq: 1})
             |> json_response(200)

    assert [%{"id" => ^second, "archived" => true}] =
             post(shared(), "/api/v1/habits/archive", %{ids: [second]}) |> json_response(200)

    filter = "/api/v1/habits?label_id=#{label_id}"
    assert [%{"id" => ^first}] = get(shared(), filter <> "&archived=false") |> json_response(200)

    assert [%{"id" => ^second}] =
             get(shared(), filter <> "&confirmed=false") |> json_response(200)

    assert [] = get(shared(), filter <> "&confirmed=true&archived=true") |> json_response(200)

    assert [%{"id" => ^first}] =
             get(shared(), "/api/v1/habits?label_id=#{topic_id}") |> json_response(200)

    unbind_path = first_labels <> "/#{label_id}"
    assert %{"unbound" => true} = delete(shared(), unbind_path) |> json_response(200)
    assert %{"unbound" => false} = delete(shared(), unbind_path) |> json_response(200)
    assert [^topic] = get(shared(), first_labels) |> json_response(200)
    assert [^project] = get(shared(), second_labels) |> json_response(200)
    assert [%{"id" => ^second}] = get(shared(), filter) |> json_response(200)

    assert %{"unbound" => true} =
             delete(shared(), second_labels <> "/#{label_id}") |> json_response(200)

    assert [] = get(shared(), filter) |> json_response(200)
    assert [^project, ^topic] = get(shared(), "/api/v1/labels") |> json_response(200)
  end

  test "uses existing authorization and rejects invalid selectors or unknown targets" do
    habit = register("valid")
    path = "/api/v1/habits/#{habit}/labels"
    missing = UUIDv7.generate()
    missing_path = "/api/v1/habits/#{missing}/labels"
    pair = %{name: "topic", value: "review"}

    for conn <- [
          get(build_conn(), "/api/v1/labels"),
          get(build_conn(), path),
          post(build_conn(), path, pair),
          delete(build_conn(), path <> "/#{missing}")
        ] do
      assert %{"error" => "unauthorized"} = json_response(conn, 401)
    end

    for body <- [
          %{},
          %{name: "topic"},
          %{name: "  ", value: "review"},
          %{name: "topic", value: String.duplicate("例", 86)},
          %{label_id: 42},
          Map.put(pair, :label_id, missing),
          Map.put(pair, :resource_type, "project")
        ] do
      assert %{"error" => "validation_error"} = post(shared(), path, body) |> json_response(422)
    end

    assert %{"error" => "not_found"} = get(shared(), missing_path) |> json_response(404)
    assert %{"error" => "not_found"} = post(shared(), missing_path, pair) |> json_response(404)

    assert %{"error" => "not_found"} =
             post(shared(), path, %{label_id: missing}) |> json_response(404)

    assert %{"error" => "not_found"} =
             delete(shared(), missing_path <> "/#{missing}") |> json_response(404)

    assert [] = get(shared(), "/api/v1/labels") |> json_response(200)
    assert [] = get(shared(), "/api/v1/habits?label_id=#{missing}") |> json_response(200)

    assert %{"error" => "validation_error"} =
             get(shared(), "/api/v1/habits?label_id=bad") |> json_response(422)
  end

  defp register(key) do
    %{"habit_id" => id} =
      post(shared(), "/api/v1/habits", %{body: key, request_id: key}) |> json_response(201)

    id
  end

  defp shared, do: authenticate(build_conn())
end
