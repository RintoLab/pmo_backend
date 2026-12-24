defmodule RintoPMOWeb.V1.DocumentClassificationTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Documents
  alias RintoPMO.DocumentsMock

  setup do
    stub_with(DocumentsMock, Documents)
    {:ok, requirement} = RintoPMO.Factory.create_requirement_fixture(%{title: "Login"})
    %{requirement: requirement}
  end

  test "creation never guesses a scope and requirement titles do not imply a kind", c do
    assert %{"error" => "intent_required"} =
             c.conn
             |> post(~p"/api/v1/documents", %{title: "RFC: Login spec"})
             |> json_response(422)

    created =
      post(c.conn, ~p"/api/v1/documents", %{
        title: "RFC: Login spec",
        requirement_id: c.requirement.id
      })

    data = json_response(created, 201)["data"]
    assert data["kind"] == "general"
    assert data["requirement_id"] == c.requirement.id
    assert data["status"] == "draft"
    refute Map.has_key?(data, "project_id")
  end

  test "requirements retain five kinds while native creation rejects lifecycle fields", c do
    for kind <- ~w(general rfc spec plan task) do
      data =
        c.conn
        |> post(~p"/api/v1/documents", %{
          title: kind,
          kind: kind,
          requirement_id: c.requirement.id
        })
        |> json_response(201)

      assert data["data"]["kind"] == kind
      assert data["data"]["requirement_id"] == c.requirement.id
      assert data["data"]["status"] == "draft"
    end

    for kind <- ["prd", "research", "tasks", "unknown", nil] do
      response =
        c.conn
        |> post(~p"/api/v1/documents", %{
          title: "Invalid",
          kind: kind,
          requirement_id: c.requirement.id
        })
        |> json_response(422)

      assert response["details"]["kind"]
    end

    for field <- ["kind", "status", "requirement_id"] do
      packet =
        Map.put(%{"scope" => "native", "title" => "Do not infer", "markdown" => ""}, field, nil)

      assert %{"details" => %{^field => _}} =
               c.conn |> post(~p"/api/v1/documents", packet) |> json_response(422)
    end
  end

  test "document creation validates its optional requirement", %{
    conn: conn,
    requirement: requirement
  } do
    data =
      conn
      |> post(~p"/api/v1/documents", %{
        title: "Spec",
        kind: "spec",
        requirement_id: requirement.id
      })
      |> json_response(201)

    assert data["data"]["requirement_id"] == requirement.id

    for id <- ["not-a-uuid", UUIDv7.generate()] do
      response =
        conn
        |> post(~p"/api/v1/documents", %{title: "Invalid", requirement_id: id})
        |> json_response(422)

      assert response["details"]["requirement_id"]
    end

    conn
    |> post(~p"/api/v1/requirements/#{requirement.id}/transitions", %{
      command_id: Ecto.UUID.generate(),
      expected_sequence: 1,
      to_status: "cancelled"
    })
    |> json_response(200)

    {:ok, _} = RintoPMO.Requirements.archive_requirement(requirement)

    response =
      conn
      |> post(~p"/api/v1/documents", %{title: "Archived", requirement_id: requirement.id})
      |> json_response(422)

    assert response["details"]["requirement_id"]
  end

  test "list defaults to independent documents, even for pins, and supports explicit scope and kind",
       %{conn: conn, requirement: requirement, current_actor: actor} do
    {:ok, public} =
      Documents.create_document(%{title: "RFC", actor_id: actor.id})

    {:ok, spec} =
      Documents.create_document(%{
        title: "Spec",
        kind: "spec",
        requirement_id: requirement.id,
        actor_id: actor.id
      })

    {:ok, _} = Documents.pin_document(spec)

    {:ok, child} =
      RintoPMO.Factory.create_requirement_fixture(%{title: "Child", parent_id: requirement.id})

    {:ok, child_doc} =
      Documents.create_document(%{
        title: "Child spec",
        kind: "spec",
        requirement_id: child.id,
        actor_id: actor.id
      })

    assert ids(get(conn, ~p"/api/v1/documents")) == [public.id]
    assert ids(get(conn, ~p"/api/v1/documents?requirement_id=none")) == [public.id]
    assert ids(get(conn, ~p"/api/v1/documents?requirement_id=#{requirement.id}")) == [spec.id]

    assert Enum.sort(ids(get(conn, ~p"/api/v1/documents?requirement_id=all&kind=spec"))) ==
             Enum.sort([spec.id, child_doc.id])

    assert ids(get(conn, ~p"/api/v1/documents?requirement_id=#{requirement.id}&kind=plan")) == []

    {:ok, _} = Documents.archive_document(spec)
    assert ids(get(conn, ~p"/api/v1/documents?requirement_id=#{requirement.id}")) == []

    assert json_response(get(conn, ~p"/api/v1/documents/#{spec.id}"), 200)["data"][
             "requirement_id"
           ] == requirement.id
  end

  test "classified requirement metadata keeps the head, and an unsafe legacy unlink is refused",
       %{
         conn: conn,
         requirement: requirement,
         current_actor: actor
       } do
    {:ok, document} =
      Documents.create_document(%{
        title: "A note",
        actor_id: actor.id,
        markdown: "## Scope\n\nKeep this content",
        requirement_id: requirement.id
      })

    {:ok, document} = Documents.formalize_document(document)
    {:ok, document} = Documents.pin_document(document)
    before = json_response(get(conn, ~p"/api/v1/documents/#{document.id}"), 200)["data"]

    updated =
      conn
      |> patch(
        ~p"/api/v1/documents/#{document.id}",
        Map.put(metadata_input(before), "kind", "spec")
      )
      |> json_response(200)

    assert updated["data"]["latest_revision"] == before["latest_revision"]
    assert updated["data"]["status"] == "formal"
    assert updated["data"]["pin"] == true
    assert updated["data"]["requirement_id"] == requirement.id
    assert ids(get(conn, ~p"/api/v1/documents")) == []

    request_path = ~p"/api/v1/documents/#{document.id}"
    binding = updated["data"]["scope_binding_id"]
    assert binding == before["scope_binding_id"]

    assert %{"error" => "intent_required"} =
             conn |> patch(request_path, %{kind: "rfc"}) |> json_response(422)

    preconditions = metadata_input(updated["data"])

    kind_only =
      conn |> patch(request_path, Map.put(preconditions, "kind", "rfc")) |> json_response(200)

    assert kind_only["data"]["requirement_id"] == requirement.id
    assert kind_only["data"]["scope_binding_id"] == binding
    assert kind_only["data"]["latest_revision"] == before["latest_revision"]

    unlinked =
      conn
      |> patch(request_path, Map.put(preconditions, "requirement_id", nil))
      |> json_response(200)

    assert unlinked["data"]["scope"] == "native"
    assert unlinked["data"]["locked"] == true
    assert unlinked["data"]["scope_binding_id"] != binding
    assert unlinked["data"]["latest_revision"] == before["latest_revision"]

    assert %{requirement_id: nil, kind: nil, status: nil, locked: true} =
             Documents.get_document!(document.id)

    assert ids(get(conn, ~p"/api/v1/documents")) == [document.id]
    assert length(Documents.list_revisions(document)) == 1
  end

  test "independent native ownership transfer requires preconditions and blocks drafts or tasks",
       c do
    for condition <- [:clean, :draft, :consumed] do
      {:ok, doc} =
        Documents.create_document(%{
          title: "Native",
          markdown: "Keep evidence",
          actor_id: c.current_actor.id
        })

      head = doc.latest_revision
      path = ~p"/api/v1/documents/#{doc.id}"

      case condition do
        :draft ->
          RintoPMO.Repo.insert!(%RintoPMO.Documents.WorkingCopy{
            document_id: doc.id,
            base_revision_id: head.id,
            actor_id: c.current_actor.id,
            version: 1,
            body: %{"title" => "Retain me", "blocks" => []}
          })

        :consumed ->
          insert(:task, document_id: doc.id)

        :clean ->
          :ok
      end

      fields = %{"kind" => "task", "requirement_id" => c.requirement.id}

      observed =
        Map.merge(fields, %{
          "scope" => "native",
          "scope_binding_id" => doc.scope_binding_id,
          "expected_requirement_id" => nil,
          "base_revision_id" => head.id,
          "expected_mode" => "direct"
        })

      assert %{"error" => "intent_required"} = c.conn |> patch(path, fields) |> json_response(422)

      assert %{"error" => "document_scope_conflict"} =
               c.conn
               |> patch(path, Map.put(observed, "scope_binding_id", UUIDv7.generate()))
               |> json_response(409)

      case condition do
        :clean ->
          transferred = c.conn |> patch(path, observed) |> json_response(200)
          assert transferred["data"]["scope"] == "requirement"
          assert transferred["data"]["requirement_id"] == c.requirement.id
          assert transferred["data"]["kind"] == "task"
          assert transferred["data"]["scope_binding_id"] != doc.scope_binding_id

        :draft ->
          assert %{"error" => _} = c.conn |> patch(path, observed) |> json_response(409)

          assert %{
                   "data" => %{
                     "id" => id,
                     "scope" => "native",
                     "latest_revision" => %{"id" => base}
                   }
                 } =
                   c.conn |> get(path) |> json_response(200)

          assert {id, base} == {doc.id, head.id}

        :consumed ->
          assert %{"error" => "validation_error"} =
                   c.conn |> patch(path, observed) |> json_response(422)

          assert %{
                   "data" => %{
                     "id" => id,
                     "scope" => "native",
                     "latest_revision" => %{"id" => base}
                   }
                 } =
                   c.conn |> get(path) |> json_response(200)

          assert {id, base} == {doc.id, head.id}
      end
    end
  end

  test "metadata rejects absent requirements and cannot modify archived documents", %{
    conn: conn,
    requirement: requirement,
    current_actor: actor
  } do
    {:ok, document} =
      Documents.create_document(%{
        title: "Spec",
        kind: "spec",
        requirement_id: requirement.id,
        actor_id: actor.id
      })

    path = ~p"/api/v1/documents/#{document.id}"
    input = conn |> get(path) |> json_response(200) |> Map.fetch!("data") |> metadata_input()

    response =
      conn
      |> patch(path, Map.put(input, "requirement_id", UUIDv7.generate()))
      |> json_response(422)

    assert response["details"]["requirement_id"]
    {:ok, _} = Documents.archive_document(document)

    assert %{"error" => "document_read_only"} =
             conn
             |> patch(path, Map.merge(input, %{"kind" => "plan", "requirement_id" => nil}))
             |> json_response(409)

    assert Documents.get_document!(document.id).kind == :spec
  end

  test "invalid list filters are reported, not ignored", %{conn: conn} do
    for params <- [%{kind: "prd"}, %{requirement_id: ""}, %{requirement_id: "bad"}] do
      assert json_response(get(conn, ~p"/api/v1/documents", params), 400)["error"] ==
               "bad_request"
    end
  end

  defp metadata_input(row) do
    %{
      "scope" => "requirement",
      "scope_binding_id" => row["scope_binding_id"],
      "base_revision_id" => row["latest_revision"]["id"],
      "expected_requirement_id" => row["requirement_id"],
      "expected_mode" => row["publish_mode"],
      "expected_status" => row["status"]
    }
  end

  defp ids(conn), do: conn |> json_response(200) |> Map.fetch!("data") |> Enum.map(& &1["id"])
end
