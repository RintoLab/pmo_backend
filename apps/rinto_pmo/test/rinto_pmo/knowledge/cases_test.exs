defmodule RintoPMO.Knowledge.CasesTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Knowledge.Cases
  alias RintoPMO.Properties

  setup do
    agent = insert(:multica_agent)

    ctx = %{
      actor_id: agent.id,
      channel: "mcp",
      sources: [],
      fits_version?: fn _, _, _ -> true end,
      verify: fn _, nil -> {:ok, nil} end,
      page: fn _, header, rows, _ ->
        {:ok, Map.put(header, :items, Enum.map(rows, &elem(&1, 1)))}
      end
    }

    {:ok, %{id: property, options: [%{id: label}]}} =
      Properties.create_property(
        %{"name" => "domain", "options" => [%{"value" => "web"}]},
        Map.take(ctx, [:actor_id, :channel])
      )

    input = %{
      "participation_confirmed" => true,
      "sharing_confirmed" => true,
      "request_id" => "first",
      "snapshot" => %{
        "label_ids" => [label],
        "subject" => "Export",
        "background" => "offline",
        "conditions" => "100% small",
        "decision" => "CSV",
        "selected_key" => "a",
        "options" => [%{"key" => "a", "summary" => "CSV", "tradeoff" => "no styles"}],
        "decider_ids" => [agent.id],
        "decision_kind" => "agent",
        "attribution_basis" => "explicit",
        "decided_at" => nil,
        "reasons" => [%{"key" => "r", "kind" => "inferred", "text" => "portable"}],
        "sources" => [
          %{"key" => "s", "kind" => "discussion", "purpose" => "decision", "summary" => "agreed"}
        ]
      }
    }

    %{input: input, ctx: ctx, label: label, property: property}
  end

  test "corrections preserve the original classification, recorder and inference", %{
    input: input,
    ctx: ctx,
    property: prop,
    label: label
  } do
    assert {:ok, %{"case_id" => id, "revision_id" => rid} = receipt} =
             Cases.call(:register, input, ctx)

    assert {:ok, ^receipt} = Cases.call(:register, input, ctx)

    assert {:error, :request_id_conflict} =
             Cases.call(:register, put_in(input, ["snapshot", "subject"], "other"), ctx)

    {:ok, _} =
      Properties.update_property(
        prop,
        %{
          "name" => "platform",
          "expected_lock_version" => 1,
          "options" => [%{"id" => label, "value" => "browser"}]
        },
        Map.take(ctx, [:actor_id, :channel])
      )

    target = %{"case_id" => id}
    other = %{ctx | actor_id: insert(:multica_agent).id}

    edit =
      Map.merge(input, %{
        "case_id" => id,
        "expected_revision_id" => rid,
        "change_note" => "correction",
        "request_id" => "second"
      })

    assert {:ok, %{"status" => "unchanged", "version" => 1}} = Cases.call(:revise, edit, other)
    change = edit |> Map.put("request_id", "new") |> put_in(["snapshot", "conditions"], "ABC")
    assert {:ok, %{"version" => 2, "revision_id" => new} = r} = Cases.call(:revise, change, other)
    assert {:ok, ^r} = Cases.call(:revise, change, other)

    assert {:error, {:case_revision_conflict, %{current_revision_id: ^new}}} =
             Cases.call(:revise, change, ctx)

    assert {:ok,
            %{snapshot: s, registered_by: first, authored_by: second, previous_revision_id: ^rid}} =
             Cases.call(:show, target, ctx)

    assert first["id"] == ctx.actor_id
    assert second["id"] == other.actor_id
    assert hd(s["reasons"])["inferred_by"] == first
    assert [%{"name" => "domain", "value" => "web"}] = s["labels"]

    assert {:ok, %{snapshot: %{"conditions" => "100% small"}, current_revision_id: ^new}} =
             Cases.call(:show, Map.put(target, "revision_id", rid), ctx)

    assert {:ok, %{items: [%{version: 2}, %{version: 1}]}} = Cases.call(:history, target, ctx)
    assert {:ok, %{items: []}} = Cases.call(:list, %{"label_ids" => [label], "q" => "%"}, ctx)

    assert {:ok, %{items: [%{revision_id: ^new}]}} =
             Cases.call(:list, %{"label_ids" => [label], "q" => "bc"}, ctx)
  end

  test "errors use original indices and invalid inputs never reserve a key", %{input: p, ctx: ctx} do
    s = p["snapshot"]

    wrong = %{
      s
      | "options" => s["options"] ++ s["options"],
        "sources" =>
          s["sources"] ++
            [
              %{
                "key" => "x",
                "kind" => "issue",
                "summary" => "issue",
                "purpose" => "decision",
                "workspace_id" => UUIDv7.generate(),
                "issue_id" => UUIDv7.generate(),
                "description_revision" => 9_007_199_254_740_992
              }
            ]
    }

    assert {:error,
            {:validation_error,
             %{
               "snapshot.options.1.key" => ["duplicate"],
               "snapshot.sources.1.description_revision" => ["invalid"]
             }}} = Cases.call(:register, %{p | "snapshot" => wrong}, ctx)

    for bad <- [
          %{"actor_id" => ctx.actor_id},
          %{"sharing_confirmed" => false},
          %{"snapshot" => %{s | "decision_kind" => "joint"}}
        ] do
      assert {:error, {:validation_error, _}} = Cases.call(:register, Map.merge(p, bad), ctx)
    end

    assert {:error, {:validation_error, %{"snapshot" => ["too_large"]}}} =
             Cases.call(:register, p, %{ctx | fits_version?: fn _, _, _ -> false end})

    assert {:ok, %{"version" => 1}} = Cases.call(:register, p, ctx)
  end
end
