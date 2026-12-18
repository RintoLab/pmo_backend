defmodule RintoPMO.EventBus.KnowledgeCardTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.EventBus.{KnowledgeCard, Receipt}
  alias RintoPMO.Knowledge.{Skill, SkillRevision, SkillRevisions}
  alias RintoPMO.Properties

  setup do
    %{audit: %{actor_id: insert(:multica_agent).id, channel: "mcp"}}
  end

  test "shows only the full plain-text name, summary and Skill link", %{audit: audit} do
    name = String.duplicate("账", 170)
    summary = "**对账** <示例> & \"引号\"\n" <> String.duplicate("核对月末余额", 110) <> "末尾"
    assert byte_size(summary) in 1_201..2_048
    assert {:ok, %{id: id}} = create(name, summary, audit)
    assert_card(Repo.one!(Receipt), id, [name, summary])
  end

  test "delayed and retried receipts read the current pair without changing the payload", %{
    audit: audit
  } do
    assert {:ok, %{id: id, revision_id: first}} = create("初版", "原概述", audit)
    event = Repo.one!(Receipt)
    assert event.payload == %{"resource_id" => id, "change" => "revision_created"}
    assert_card(event, id, ["初版", "原概述"])

    assert {:ok, _} =
             SkillRevisions.create(
               %{skill_id: id, base_revision_id: first, name: "新版", summary: "新概述", body: "新正文"},
               audit
             )

    assert {:ok, %{options: [%{id: label}]}} =
             Properties.create_property(
               %{"name" => "Area", "options" => [%{"value" => "Web"}]},
               audit
             )

    assert {:ok, _} = SkillRevisions.label(:bind, %{id: id, label_id: label}, audit)

    assert {:ok, %{unbound: true}} =
             SkillRevisions.label(:unbind, %{id: id, label_id: label}, audit)

    receipts = Repo.all(from r in Receipt, where: r.type == "skill.updated")

    assert Enum.frequencies_by(receipts, & &1.payload) == %{
             event.payload => 2,
             %{"resource_id" => id, "change" => "label_bound"} => 1,
             %{"resource_id" => id, "change" => "label_unbound"} => 1
           }

    for receipt <- receipts, do: assert_card(receipt, id, ["新版", "新概述"])
  end

  test "uses legacy names only without a revision and omits absent summaries", %{audit: audit} do
    skill = legacy("原名", audit)
    assert_card(update_event(skill.id), skill.id, ["原名"])

    for summary <- [nil, " \n "] do
      id = with_revision(legacy("旧名", audit), "生效名", summary)
      assert_card(update_event(id), id, ["生效名"])
    end
  end

  test "rejects missing records and unusable names instead of showing identifiers", %{
    audit: audit
  } do
    bad_revision = with_revision(legacy("不应回退", audit), "  ", "有效概述")

    for id <- [bad_revision, legacy(nil, audit).id, UUIDv7.generate(), "invalid", nil] do
      assert {:error, :not_found} = KnowledgeCard.render(update_event(id), Ecto.UUID.generate())
    end
  end

  test "omits only the button without a configured web origin", %{audit: audit} do
    origin = Application.fetch_env!(:rinto_pmo, :reference_origin)
    on_exit(fn -> Application.put_env(:rinto_pmo, :reference_origin, origin) end)
    Application.delete_env(:rinto_pmo, :reference_origin)
    assert {:ok, _} = create("名称", "概述", audit)
    assert {:ok, card} = KnowledgeCard.render(Repo.one!(Receipt), Ecto.UUID.generate())
    assert Enum.map(card.body.elements, & &1.text.content) == ["名称", "概述"]
  end

  defp create(name, summary, audit),
    do: SkillRevisions.create(%{name: name, summary: summary, body: "正文专用标记"}, audit)

  defp legacy(name, audit) do
    Repo.insert!(%Skill{
      actor_id: audit.actor_id,
      name: name,
      body: "遗留正文",
      recorded_at: DateTime.utc_now(),
      recorded_via: audit
    })
  end

  defp with_revision(skill, name, summary) do
    revision =
      Repo.insert!(%SkillRevision{
        skill_id: skill.id,
        content_seq: 1,
        name: name,
        summary: summary,
        body: "修订正文"
      })

    Repo.update!(change(skill, current_revision_id: revision.id))
    skill.id
  end

  defp update_event(id),
    do: %{type: "skill.updated", payload: %{"resource_id" => id, "change" => "source_reviewed"}}

  defp assert_card(event, id, contents) do
    assert {:ok, %{schema: "2.0", body: %{elements: elements}} = card} =
             KnowledgeCard.render(event, Ecto.UUID.generate())

    refute Map.has_key?(card, :header)
    {blocks, [button]} = Enum.split(elements, -1)

    assert Enum.map(blocks, fn %{tag: "div", text: %{tag: "plain_text", content: value}} ->
             value
           end) == contents

    assert %{
             tag: "button",
             text: %{tag: "plain_text", content: "查看详情"},
             behaviors: [%{type: "open_url", default_url: url}]
           } = button

    assert url == "https://pmo.example.test:8443/skills/#{id}"
  end
end
