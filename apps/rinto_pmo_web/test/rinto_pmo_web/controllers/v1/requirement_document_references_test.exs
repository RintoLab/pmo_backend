defmodule RintoPMOWeb.V1.RequirementDocumentReferencesTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Documents
  alias RintoPMO.DocumentsMock
  alias RintoPMO.Repo

  setup do
    project = insert(:project)
    %{project: project, requirement: insert(:requirement, project: project)}
  end

  test "returns only direct document links, by target ID, including targets in other projects", %{
    conn: conn,
    current_actor: actor,
    project: project,
    requirement: requirement
  } do
    other = insert(:requirement)
    transitive = create_doc(actor, project_id: project.id)

    target =
      create_doc(actor,
        requirement_id: other.id,
        kind: "spec",
        title: "Same title",
        markdown: cite(transitive)
      )

    same_title = create_doc(actor, project_id: project.id, kind: "plan", title: "Same title")
    own = create_doc(actor, requirement_id: requirement.id)
    source = create_doc(actor, requirement_id: requirement.id)
    block_only = create_doc(actor, project_id: project.id, markdown: "A block")
    [block] = block_only.latest_revision.blocks
    archived = create_doc(actor, project_id: project.id)
    missing = create_doc(actor, project_id: project.id)
    code_only = create_doc(actor, project_id: project.id)

    body =
      Enum.map_join([target, target, same_title, own, source, archived, missing], "\n\n", &cite/1) <>
        "\n\n[block](rinto://block/#{block.block_id})\n\n```\n#{cite(code_only)}\n```"

    assert %{outcome: :published} = put_body(source, actor, body)
    assert {:ok, _} = Documents.archive_document(archived)
    Repo.delete!(missing)

    # Cross-project is not a restriction in the single-user REST model.
    expect(DocumentsMock, :get_document!, &Documents.get_document!/1)
    shown = conn |> get(~p"/api/v1/documents/#{target.id}") |> json_response(200)
    assert shown["data"]["requirement_id"] == other.id

    expected =
      [
        %{"id" => target.id, "title" => "Same title", "kind" => "spec"},
        %{"id" => same_title.id, "title" => "Same title", "kind" => "plan"}
      ]
      |> Enum.sort_by(& &1["id"])

    assert references(conn, requirement) == expected
    assert Documents.get_document!(target.id).requirement_id == other.id
    assert Documents.get_document!(same_title.id).requirement_id == nil
    denied = build_conn() |> get(references_path(requirement)) |> json_response(401)
    refute Map.has_key?(denied, "data")
    refute Jason.encode!(denied) =~ target.id
    refute Jason.encode!(denied) =~ "Same title"
  end

  test "counts current committed bodies across sources and drops a target after the last link is removed",
       %{
         conn: conn,
         current_actor: actor,
         project: project,
         requirement: requirement
       } do
    target = create_doc(actor, project_id: project.id, title: "Current target")
    obsolete = create_doc(actor, project_id: project.id)
    a = create_doc(actor, requirement_id: requirement.id, markdown: cite(obsolete))
    b = create_doc(actor, requirement_id: requirement.id, markdown: cite(target))
    assert %{outcome: :published} = put_body(a, actor, cite(target))
    expected = [%{"id" => target.id, "title" => "Current target", "kind" => "general"}]
    assert references(conn, requirement) == expected

    assert %{outcome: :published} = put_body(a, actor, "No reference")
    assert references(conn, requirement) == expected

    assert %{outcome: :published} = put_body(b, actor, "No reference left")
    assert references(conn, requirement) == []
  end

  test "excludes working copies, child documents, archived sources, description and backlinks", %{
    conn: conn,
    current_actor: actor,
    project: project,
    requirement: requirement
  } do
    target = create_doc(actor, project_id: project.id)
    own = create_doc(actor, requirement_id: requirement.id)
    {:ok, formal} = Documents.formalize_document(own)
    assert %{outcome: :working_copy_saved} = put_body(formal, actor, cite(target))

    archived = create_doc(actor, requirement_id: requirement.id, markdown: cite(target))
    assert {:ok, _} = Documents.archive_document(archived)
    child = insert(:requirement, project: project, parent_id: requirement.id)
    create_doc(actor, requirement_id: child.id, markdown: cite(target))
    create_doc(actor, project_id: project.id, markdown: cite(own))
    requirement |> Ecto.Changeset.change(description: cite(target)) |> Repo.update!()

    assert references(conn, requirement) == []
  end

  test "distinguishes an empty list from malformed and missing requirements", %{
    conn: conn,
    requirement: requirement
  } do
    assert references(conn, requirement) == []
    assert response(get(conn, ~p"/api/v1/requirements/bad-id/document-references"), 400)

    assert response(
             get(conn, ~p"/api/v1/requirements/#{UUIDv7.generate()}/document-references"),
             404
           )
  end

  defp create_doc(actor, attrs) do
    {:ok, document} =
      attrs
      |> Map.new()
      |> Map.put_new(:title, "Fixture document")
      |> Map.put(:actor_id, actor.id)
      |> Documents.create_document()

    document
  end

  defp put_body(document, actor, markdown) do
    current = Documents.get_document!(document.id).latest_revision

    ops =
      Enum.map(current.blocks, &%{"op" => "delete", "block_id" => &1.block_id}) ++
        [%{"op" => "insert_after", "after_block_id" => nil, "content" => markdown}]

    assert {:ok, result} =
             Documents.update_content(document, actor, %{
               "base_revision_id" => current.id,
               "block_ops" => ops
             })

    result
  end

  defp cite(doc), do: "[target](rinto://document/#{doc.id})"

  defp references_path(requirement),
    do: ~p"/api/v1/requirements/#{requirement.id}/document-references"

  defp references(conn, requirement) do
    conn |> get(references_path(requirement)) |> json_response(200) |> Map.fetch!("data")
  end
end
