defmodule RintoPMOWeb.V1.CaseDeletionDocumentLabelsTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query

  alias RintoPMO.Cases.Case
  alias RintoPMO.Documents.{DocumentLabel, NativeDocuments, WorkingCopy}
  alias RintoPMO.Knowledge.Label
  alias RintoPMO.Properties
  alias RintoPMO.Repo

  setup %{current_actor: owner} do
    options = for i <- 1..25, do: %{"value" => "tag-#{String.pad_leading("#{i}", 2, "0")}"}

    {:ok, %{options: labels}} =
      Properties.create_property(
        %{
          "name" => "CaseDocTag-#{System.unique_integer([:positive])}",
          "options" => options
        },
        %{actor_id: owner.id, channel: "test"}
      )

    {:ok, extra_prop} =
      Properties.create_property(
        %{
          "name" => "CaseSwapTag-#{System.unique_integer([:positive])}",
          "options" => [%{"value" => "swap-in"}]
        },
        %{actor_id: owner.id, channel: "test"}
      )

    %{owner: owner, labels: labels, swap_label: hd(extra_prop.options)}
  end

  defp create_case(conn, title \\ "Case With Labels") do
    conn
    |> post("/api/v1/cases", %{
      request_id: UUIDv7.generate(),
      title: title,
      markdown: "Case body text"
    })
    |> json_response(201)
  end

  test "mixed-version guard: old client succeeds with 0 doc labels, gets 422 on doc labels (read & concurrent delete), and rejects invalid params",
       %{conn: conn, labels: [l1 | _]} do
    c = create_case(conn)
    id = c["id"]
    doc_id = c["content_document_id"]

    # Old client with 0 document labels gets legacy 3-group shape
    legacy_impact = conn |> get("/api/v1/cases/#{id}/deletion-impact") |> json_response(200)
    refute Map.has_key?(legacy_impact["counts"], "document_labels")
    refute Map.has_key?(legacy_impact["groups"], "document_labels")
    refute Map.has_key?(legacy_impact, "content_document_id")
    refute Map.has_key?(legacy_impact, "document_id")
    refute Map.has_key?(legacy_impact, "document_revision_id")
    old_version = legacy_impact["impact_version"]

    # Invalid include_document_labels & duplicate params -> 422
    for qs <- [
          "include_document_labels=false",
          "include_document_labels=1",
          "include_document_labels=",
          "include_document_labels=true&include_document_labels=true",
          "group=document_labels&cursor=abc&expected_impact=#{old_version}"
        ] do
      assert %{"error" => "validation_error"} =
               conn |> get("/api/v1/cases/#{id}/deletion-impact?#{qs}") |> json_response(422)
    end

    for qs <- [
          "expected_impact=#{old_version}&include_document_labels=false",
          "expected_impact=#{old_version}&include_document_labels=1",
          "expected_impact=#{old_version}&include_document_labels=true&include_document_labels=true"
        ] do
      assert %{"error" => "validation_error"} =
               conn |> delete("/api/v1/cases/#{id}?#{qs}") |> json_response(422)
    end

    # Now bind a document label concurrently after old client fetched impact
    conn |> put("/api/v1/documents/#{doc_id}/labels/#{l1.id}", %{}) |> json_response(200)

    # Old client GET /deletion-impact without include_document_labels=true -> 422 without impact_version
    upgrade_err = conn |> get("/api/v1/cases/#{id}/deletion-impact") |> json_response(422)
    assert upgrade_err["error"] == "deletion_impact_upgrade_required"
    refute Map.has_key?(upgrade_err, "impact_version")

    # Old client DELETE with old_version and without include_document_labels=true -> 422 BEFORE 409
    assert %{"error" => "deletion_impact_upgrade_required"} =
             conn
             |> delete("/api/v1/cases/#{id}?expected_impact=#{old_version}")
             |> json_response(422)

    assert Repo.get(Case, id) != nil

    # New client with stale old_version AND include_document_labels=true -> 409 case_impact_changed
    assert %{"error" => "case_impact_changed"} =
             conn
             |> delete(
               "/api/v1/cases/#{id}?expected_impact=#{old_version}&include_document_labels=true"
             )
             |> json_response(409)
  end

  test "4th group document_labels supports >20 pagination, detects same-count swap (409), and cleans up only this Case's document_labels",
       %{conn: conn, owner: owner, labels: labels, swap_label: swap_label} do
    c = create_case(conn, "Paged Labels Case")
    id = c["id"]
    doc_id = c["content_document_id"]

    # Another native document sharing one of the same labels (must NOT be touched on Case delete)
    {:ok, other_doc} =
      NativeDocuments.create(owner, %{
        "scope" => "native",
        "title" => "Unrelated Native",
        "markdown" => "Keep my labels"
      })

    first_label = hd(labels)

    conn
    |> put("/api/v1/documents/#{other_doc.id}/labels/#{first_label.id}", %{})
    |> json_response(200)

    # New client on 0 doc labels still returns document_labels count=0 and empty page
    empty_impact =
      conn
      |> get("/api/v1/cases/#{id}/deletion-impact?include_document_labels=true")
      |> json_response(200)

    assert empty_impact["counts"]["document_labels"] == 0
    assert empty_impact["groups"]["document_labels"] == %{"items" => [], "next_cursor" => nil}

    # Bind 25 document labels to the Case's content document
    for label <- labels do
      conn |> put("/api/v1/documents/#{doc_id}/labels/#{label.id}", %{}) |> json_response(200)
    end

    expected_sorted_ids = labels |> Enum.map(& &1.id) |> Enum.sort()

    # Page 1: 20 items + next_cursor
    page1 =
      conn
      |> get("/api/v1/cases/#{id}/deletion-impact?include_document_labels=true")
      |> json_response(200)

    refute Map.has_key?(page1, "content_document_id")
    assert page1["counts"]["document_labels"] == 25
    assert length(page1["groups"]["document_labels"]["items"]) == 20
    cursor1 = page1["groups"]["document_labels"]["next_cursor"]
    assert is_binary(cursor1)
    v1 = page1["impact_version"]

    # Page 2: remaining 5 items + next_cursor: nil
    page2 =
      conn
      |> get(
        "/api/v1/cases/#{id}/deletion-impact?include_document_labels=true&group=document_labels&cursor=#{URI.encode_www_form(cursor1)}&expected_impact=#{v1}"
      )
      |> json_response(200)

    assert page2["group"] == "document_labels"
    assert page2["impact_version"] == v1
    assert length(page2["items"]) == 5
    assert page2["next_cursor"] == nil

    all_paged_ids =
      Enum.map(page1["groups"]["document_labels"]["items"], & &1["id"]) ++
        Enum.map(page2["items"], & &1["id"])

    assert all_paged_ids == expected_sorted_ids

    # Same-count swap: unbind 1 label and bind swap_label (count remains 25) -> 409 on both paging and delete!
    last_label = List.last(labels)

    assert response(delete(conn, "/api/v1/documents/#{doc_id}/labels/#{last_label.id}"), 204) ==
             ""

    conn |> put("/api/v1/documents/#{doc_id}/labels/#{swap_label.id}", %{}) |> json_response(200)

    assert %{"error" => "case_impact_changed"} =
             conn
             |> get(
               "/api/v1/cases/#{id}/deletion-impact?include_document_labels=true&group=document_labels&cursor=#{URI.encode_www_form(cursor1)}&expected_impact=#{v1}"
             )
             |> json_response(409)

    assert %{"error" => "case_impact_changed"} =
             conn
             |> delete("/api/v1/cases/#{id}?expected_impact=#{v1}&include_document_labels=true")
             |> json_response(409)

    # Fresh impact + delete succeeds
    %{"impact_version" => v2, "counts" => %{"document_labels" => 25}} =
      conn
      |> get("/api/v1/cases/#{id}/deletion-impact?include_document_labels=true")
      |> json_response(200)

    assert v2 != v1

    assert response(
             delete(
               conn,
               "/api/v1/cases/#{id}?expected_impact=#{v2}&include_document_labels=true"
             ),
             204
           ) == ""

    assert Repo.get(Case, id) == nil

    assert Repo.aggregate(from(dl in DocumentLabel, where: dl.document_id == ^doc_id), :count) ==
             0

    # Label catalog and unrelated document's bindings remain intact
    assert Repo.get(Label, first_label.id) != nil

    assert Repo.exists?(
             from(dl in DocumentLabel,
               where: dl.document_id == ^other_doc.id and dl.label_id == ^first_label.id
             )
           )
  end

  test "remaining unexpected owner tables still block Case deletion and roll back document_labels deletion",
       %{conn: conn, owner: owner, labels: [l1 | _]} do
    c = create_case(conn, "Blocked Delete Case")
    id = c["id"]
    doc_id = c["content_document_id"]
    rev_id = c["revision_id"]

    conn |> put("/api/v1/documents/#{doc_id}/labels/#{l1.id}", %{}) |> json_response(200)

    %{"impact_version" => version} =
      conn
      |> get("/api/v1/cases/#{id}/deletion-impact?include_document_labels=true")
      |> json_response(200)

    # 1. Unexpected reference in tasks blocks deletion before deleting labels
    task = insert(:task, document_id: doc_id)

    assert %{"error" => "case_content_unavailable"} =
             conn
             |> delete(
               "/api/v1/cases/#{id}?expected_impact=#{version}&include_document_labels=true"
             )
             |> json_response(503)

    assert Repo.get(Case, id) != nil

    assert Repo.exists?(
             from(dl in DocumentLabel,
               where: dl.document_id == ^doc_id and dl.label_id == ^l1.id
             )
           )

    Repo.delete!(task)

    # 2. Unexpected reference in document_working_copies also blocks deletion
    wc =
      Repo.insert!(%WorkingCopy{
        document_id: doc_id,
        base_revision_id: rev_id,
        actor_id: owner.id,
        version: 1,
        body: %{"title" => "Unexpected WC", "blocks" => []},
        pending: []
      })

    assert %{"error" => "case_content_unavailable"} =
             conn
             |> delete(
               "/api/v1/cases/#{id}?expected_impact=#{version}&include_document_labels=true"
             )
             |> json_response(503)

    assert Repo.exists?(
             from(dl in DocumentLabel,
               where: dl.document_id == ^doc_id and dl.label_id == ^l1.id
             )
           )

    Repo.delete!(wc)

    # 3. Mid-transaction failure AFTER document_labels deletion rolls back labels, Case, and Document
    trigger_fn = "rinto81_fail_case_delete_#{System.unique_integer([:positive])}"

    Repo.query!("""
    CREATE OR REPLACE FUNCTION #{trigger_fn}() RETURNS trigger AS $$
    BEGIN
      IF OLD.id = '#{id}'::uuid THEN
        RAISE EXCEPTION 'simulated_post_label_delete_failure';
      END IF;
      RETURN OLD;
    END;
    $$ LANGUAGE plpgsql;
    """)

    Repo.query!("""
    CREATE TRIGGER #{trigger_fn}_trg
    BEFORE DELETE ON cases
    FOR EACH ROW EXECUTE FUNCTION #{trigger_fn}();
    """)

    assert_raise Postgrex.Error, ~r/simulated_post_label_delete_failure/, fn ->
      delete(conn, "/api/v1/cases/#{id}?expected_impact=#{version}&include_document_labels=true")
    end

    assert Repo.get(Case, id) != nil

    assert Repo.exists?(
             from(dl in DocumentLabel,
               where: dl.document_id == ^doc_id and dl.label_id == ^l1.id
             )
           )
  end

  test "OpenAPI contract matches live responses for 4th group continuation, label candidates, and document labels",
       %{conn: conn, labels: labels} do
    openapi_path = Path.expand("../../../../../../openapi.yaml", __DIR__)

    [spec] =
      :yamerl_constr.file(String.to_charlist(openapi_path), [
        :str_node_as_binary,
        map_node_format: :map
      ])

    continuation_props =
      get_in(spec, ["components", "schemas", "CaseImpactContinuation", "allOf"])
      |> Enum.find(&Map.has_key?(&1, "properties"))
      |> get_in(["properties", "group", "enum"])

    assert "document_labels" in continuation_props

    assert get_in(spec, [
             "paths",
             "/documents/label-candidates",
             "get",
             "responses",
             "200",
             "$ref"
           ]) == "#/components/responses/DocumentLabelCandidateList"

    cand_schema =
      get_in(spec, [
        "components",
        "responses",
        "DocumentLabelCandidateList",
        "content",
        "application/json",
        "schema"
      ])

    assert cand_schema["required"] == ["data"]
    refute Map.has_key?(cand_schema["properties"], "writable")

    cand_resp = conn |> get("/api/v1/documents/label-candidates") |> json_response(200)
    assert Map.keys(cand_resp) == ["data"]

    lbl_schema =
      get_in(spec, [
        "components",
        "responses",
        "DocumentLabelList",
        "content",
        "application/json",
        "schema"
      ])

    assert Enum.sort(lbl_schema["required"]) == ["data", "writable"]

    c = create_case(conn, "OpenAPI Contract Case")
    doc_id = c["content_document_id"]

    for l <- Enum.take(labels, 21) do
      conn |> put("/api/v1/documents/#{doc_id}/labels/#{l.id}", %{}) |> json_response(200)
    end

    lbl_resp = conn |> get("/api/v1/documents/#{doc_id}/labels") |> json_response(200)
    assert Enum.sort(Map.keys(lbl_resp)) == ["data", "writable"]
    assert is_boolean(lbl_resp["writable"])

    p1 =
      conn
      |> get("/api/v1/cases/#{c["id"]}/deletion-impact?include_document_labels=true")
      |> json_response(200)

    cursor = p1["groups"]["document_labels"]["next_cursor"]

    p2 =
      conn
      |> get(
        "/api/v1/cases/#{c["id"]}/deletion-impact?include_document_labels=true&group=document_labels&cursor=#{URI.encode_www_form(cursor)}&expected_impact=#{p1["impact_version"]}"
      )
      |> json_response(200)

    assert p2["group"] in continuation_props
    assert is_binary(p2["id"]) and is_binary(p2["impact_version"]) and is_list(p2["items"])
  end
end
