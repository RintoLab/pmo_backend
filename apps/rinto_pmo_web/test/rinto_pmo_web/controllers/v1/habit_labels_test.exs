defmodule RintoPMOWeb.V1.HabitLabelsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  test "the Web projection shows direct labels and independent state filters after MCP changes" do
    first = register("first")
    second = register("second")
    detail = "/api/v1/knowledge-library?tab=habit&id="

    assert %{"labels" => []} = get(shared(), detail <> first) |> json_response(200)

    %{id: project, name: "project", value: "PMO"} = create_label(" project ", "PMO ")
    %{id: topic} = create_label("topic", "review")
    bind(first, project)
    bind(first, project)
    bind(second, project)
    bind(first, topic)

    assert %{"labels" => [%{"id" => ^project}, %{"id" => ^topic}]} =
             get(shared(), detail <> first) |> json_response(200)

    assert %{"labels" => [%{"id" => ^project}]} =
             get(shared(), detail <> second) |> json_response(200)

    assert %{"confirmed" => true} =
             post(shared(), "/api/v1/habits/#{first}/confirm", %{expected_content_seq: 1})
             |> json_response(200)

    assert {:ok, [%{id: ^second, archived: true}]} =
             call(All, "habit_archive", %{"ids" => [second]})

    filter = "/api/v1/knowledge-library?tab=habit&label_id=#{project}"

    assert %{"records" => [%{"id" => ^first}]} =
             get(shared(), filter <> "&archived=false") |> json_response(200)

    assert %{"records" => [%{"id" => ^second}]} =
             get(shared(), filter <> "&confirmed=false") |> json_response(200)

    assert %{"records" => []} =
             get(shared(), filter <> "&confirmed=true&archived=true") |> json_response(200)

    assert {:ok, %{unbound: true}} =
             call(All, "habit_label_unbind", %{"id" => first, "label_id" => project})

    assert {:ok, %{unbound: false}} =
             call(All, "habit_label_unbind", %{"id" => first, "label_id" => project})

    assert %{"labels" => [%{"id" => ^topic}]} =
             get(shared(), detail <> first) |> json_response(200)

    assert %{"records" => [%{"id" => ^second}]} = get(shared(), filter) |> json_response(200)

    assert {:ok, %{unbound: true}} =
             call(All, "habit_label_unbind", %{"id" => second, "label_id" => project})

    assert %{"records" => [], "labels" => [%{"id" => ^project}, %{"id" => ^topic}]} =
             get(shared(), filter) |> json_response(200)
  end

  test "page label reads require authorization and reject invalid selectors or missing records" do
    habit = register("valid")
    missing = UUIDv7.generate()
    path = "/api/v1/knowledge-library?tab=habit"
    assert %{"error" => "unauthorized"} = get(build_conn(), path) |> json_response(401)

    assert %{"error" => "unauthorized"} =
             get(build_conn(), path <> "&id=#{habit}") |> json_response(401)

    assert %{"error" => "not_found"} =
             get(shared(), path <> "&id=#{missing}") |> json_response(404)

    assert %{"error" => "validation_error"} =
             get(shared(), path <> "&label_id=bad") |> json_response(422)

    assert %{"records" => [], "labels" => []} =
             get(shared(), path <> "&label_id=#{missing}") |> json_response(200)
  end

  defp register(key) do
    assert {:ok, %{"habit_id" => id}} =
             call(All, "habit_register", %{"body" => key, "request_id" => key})

    id
  end

  defp create_label(name, value) do
    assert {:ok, label} = call(All, "label_create", %{"name" => name, "value" => value})
    label
  end

  defp bind(habit, label) do
    assert {:ok, %{id: ^label}} =
             call(All, "habit_label_bind", %{"id" => habit, "label_id" => label})
  end

  defp shared, do: authenticate(build_conn())
end
