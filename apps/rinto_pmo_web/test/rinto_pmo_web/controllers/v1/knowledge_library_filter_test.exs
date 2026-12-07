defmodule RintoPMOWeb.V1.KnowledgeLibraryFilterTest do
  use RintoPMOWeb.ConnCase,
    async: true,
    parameterize: [
      %{tab: :fact, context: RintoPMO.Knowledge.Facts},
      %{tab: :habit, context: RintoPMO.Knowledge.Habits}
    ]

  alias RintoPMO.Knowledge.Labels

  setup %{tab: tab, context: context} do
    audit = %{actor_id: insert(:multica_agent).id, channel: "mcp"}
    {a_only, a_revision} = register(context, tab, "A only", audit)
    {b_only, _} = register(context, tab, "B only", audit)
    {both, both_revision} = register(context, tab, "A and B", audit)
    {unlabeled, _} = register(context, tab, "Unlabeled", audit)

    assert {:ok, %{id: a}} = Labels.bind(tab, a_only, {:pair, "topic", "A"}, audit)
    assert {:ok, %{id: b}} = Labels.bind(tab, b_only, {:pair, "topic", "B"}, audit)
    assert {:ok, _} = Labels.bind(tab, both, {:id, a}, audit)
    assert {:ok, _} = Labels.bind(tab, both, {:id, b}, audit)

    for {id, revision} <- [{a_only, a_revision}, {both, both_revision}] do
      assert {:ok, _} =
               context.confirm(
                 %{id: id, revision_id: revision, expected_current_revision_id: nil},
                 audit
               )
    end

    assert {:ok, _} = context.archive(%{ids: [a_only, unlabeled]}, audit)

    %{a_only: a_only, b_only: b_only, both: both, unlabeled: unlabeled, a: a, b: b}
  end

  test "omitted filters include all confirmation and archive states", data do
    %{tab: tab, a_only: a_only, b_only: b_only, both: both, unlabeled: unlabeled} = data

    assert ids(tab) == Enum.sort([a_only, b_only, both, unlabeled])
    assert ids(tab, confirmed: true) == Enum.sort([a_only, both])
    assert ids(tab, confirmed: false) == Enum.sort([b_only, unlabeled])
    assert ids(tab, archived: true) == Enum.sort([a_only, unlabeled])
    assert ids(tab, archived: false) == Enum.sort([b_only, both])
  end

  test "ANY returns each record at most once; ALL requires every distinct label", data do
    %{tab: tab, a_only: a_only, b_only: b_only, both: both, a: a, b: b} = data
    selected = "#{a},#{b}"
    unknown = UUIDv7.generate()

    assert ids(tab, label_ids: selected, label_match: "any") == Enum.sort([a_only, b_only, both])
    assert ids(tab, label_ids: selected) == Enum.sort([a_only, b_only, both])
    assert ids(tab, label_ids: selected, label_match: "all") == [both]
    assert ids(tab, label_ids: "#{selected},#{String.upcase(a)}", label_match: "all") == [both]
    assert ids(tab, label_ids: "#{a},#{unknown}", label_match: "all") == []
    assert ids(tab, label_ids: "#{a},#{unknown}", label_match: "any") == Enum.sort([a_only, both])
  end

  test "label predicates intersect explicit status filters and removing labels keeps those filters",
       %{tab: tab, a_only: a_only, both: both, unlabeled: unlabeled, a: a, b: b} do
    assert ids(tab, label_ids: "#{a},#{b}", confirmed: true, archived: true) == [a_only]
    assert ids(tab, label_ids: "#{a},#{b}", label_match: "all", archived: true) == []
    assert ids(tab, label_ids: a, confirmed: false, archived: true) == []
    assert ids(tab, label_match: "all", confirmed: false, archived: true) == [unlabeled]
    assert ids(tab, confirmed: false, archived: true) == [unlabeled]
    assert ids(tab, label_id: a) == Enum.sort([a_only, both])
    assert ids(tab, label_id: a, confirmed: true, archived: false) == [both]
  end

  test "malformed label filters and simultaneous legacy and plural IDs are rejected", %{
    tab: tab,
    a: a
  } do
    for {filters, invalid_field} <- [
          {[label_ids: "#{a},invalid"], "label_ids"},
          {[label_ids: ""], "label_ids"},
          {[label_ids: Enum.join(List.duplicate(a, 51), ",")], "label_ids"},
          {[{"label_ids[]", a}], "label_ids"},
          {[label_ids: a, label_match: "either"], "label_match"},
          {[label_id: a, label_ids: a], "label_ids"}
        ] do
      assert %{"error" => "validation_error", "details" => details} =
               tab |> library(filters) |> json_response(422)

      assert Map.has_key?(details, invalid_field)
    end
  end

  test "plural filters are restricted to facts and habits lists", %{tab: tab, a_only: id, a: a} do
    assert %{"detail" => %{"id" => ^id}} = tab |> library(id: id) |> json_response(200)

    assert %{"error" => "validation_error"} =
             tab |> library(id: id, label_ids: a) |> json_response(422)

    assert %{"error" => "validation_error"} =
             :skill |> library(label_ids: a) |> json_response(422)
  end

  defp register(context, tab, statement, audit) do
    id_key = "#{tab}_id"
    attrs = %{subject: statement, statement: statement, request_id: statement}

    assert {:ok, %{^id_key => id, "pending_revision_id" => revision}} =
             context.register(attrs, audit)

    {id, revision}
  end

  defp ids(tab, filters \\ []) do
    assert %{"records" => records} = tab |> library(filters) |> json_response(200)
    records |> Enum.map(&Map.fetch!(&1, "id")) |> Enum.sort()
  end

  defp library(tab, filters) do
    query = URI.encode_query([{:tab, tab} | filters])
    get(authenticate(build_conn()), "/api/v1/knowledge-library?#{query}")
  end
end
