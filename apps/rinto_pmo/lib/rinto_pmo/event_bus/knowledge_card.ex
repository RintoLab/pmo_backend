defmodule RintoPMO.EventBus.KnowledgeCard do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias RintoPMO.EventBus.{ApprovalRevision, FactCardAction}
  alias RintoPMO.Knowledge.{Facts, Labels, Skill, SkillRevision}
  alias RintoPMO.Repo

  # Cap each excerpt so all three still fit alongside the card's controls,
  # even when JSON must escape characters in the original text.
  @preview_bytes 1_200
  @label_text_bytes 2_000
  @types RintoPMO.EventBus.knowledge_types()
  @candidate_events %{
    {"habit.revision_proposed", "created"} => :habit_confirm,
    {"habit.revision_proposed", "edited"} => :habit_confirm,
    {"habit.revision_proposed", "corrected"} => :habit_confirm,
    {"fact.revision_proposed", "created"} => :fact_confirm,
    {"fact.revision_proposed", "corrected"} => :fact_confirm,
    {"fact.revision_proposed", "edited"} => :fact_confirm,
    # Old types are only recognized when validating historical card receipts.
    {"habit.created", "created"} => :habit_confirm,
    {"habit.updated", "edited"} => :habit_confirm,
    {"habit.updated", "corrected"} => :habit_confirm,
    {"fact.created", "created"} => :fact_confirm,
    {"fact.updated", "corrected"} => :fact_confirm,
    {"skill.created", "created"} => :skill_confirm,
    {"skill.updated", "edited"} => :skill_confirm
  }

  def render(%{type: type} = event, _delivery)
      when type in ["fact.revision_decided", "habit.revision_decided"] do
    case event.payload do
      %{"revision_id" => revision_id, "change" => decision}
      when is_binary(revision_id) and decision in ["confirmed", "rejected"] ->
        with {:ok, kind, id, revision} <- ApprovalRevision.decision(event) do
          {resource, version} = result_identity(kind, revision)

          elements =
            [text_block("#{resource} #{id}", "normal"), version] ++
              preview("所审正文", revision.statement, "heading-2")

          {:ok, v2_card(terminal_header(resource, decision), elements)}
        end

      _ ->
        {:error, :invalid_decision}
    end
  end

  def render(
        %{
          type: "fact." <> _ = type,
          payload: %{"resource_id" => id, "change" => change} = payload
        } =
          event,
        delivery
      )
      when type in @types do
    header = %{title: text(type), template: "blue"}
    revision = payload["revision_id"] || get_in(payload, ["confirmation", "revision_id"])
    summary = [%{tag: "div", text: text("事实 #{id} · #{change}")}]

    case fact_review_elements(event) do
      {:ok, snapshot} ->
        {:ok, render_approval(:fact, snapshot, {:pending, event, delivery, "fact_review"})}

      :notice when is_binary(revision) ->
        elements =
          summary ++ [fact_snapshot(payload, revision)] ++ fact_link(id, revision, :legacy)

        {:ok, %{header: header, elements: elements}}

      :notice ->
        {:ok, %{header: header, elements: summary}}
    end
  end

  def render(
        %{type: type, payload: %{"resource_id" => id, "change" => change}} = event,
        delivery
      )
      when type in @types do
    case action(event) do
      {:ok, operation, params} ->
        value = %{
          "kind" => "knowledge_confirm",
          "operation" => Atom.to_string(operation),
          "delivery_id" => delivery,
          "params" => params
        }

        button = %{tag: "button", type: "primary", text: text("确认此版本"), value: value}
        {:ok, legacy_card(type, id, change, [%{tag: "action", actions: [button]}])}

      :none when type == "skill.updated" ->
        skill_notice(id)

      :none ->
        {:ok, legacy_card(type, id, change, [])}
    end
  end

  def render(_event, _delivery), do: {:error, :unknown_type}

  def render_approval(:fact, revision, {:pending, event, delivery, "fact_review"}) do
    review =
      fact_preview(revision) ++
        labels(:fact, revision.fact_id) ++ [%{tag: "hr"} | review_actions(:fact, delivery)]

    footer = review_footer(revision.fact_id, revision.revision_id, event.payload)
    v2_card(review_header(event.payload["change"]), review ++ [%{tag: "hr"}, footer])
  end

  def render_approval(:habit, revision, {:pending, _event, delivery, "habit_review"}) do
    elements =
      habit_preview(revision) ++
        labels(:habit, revision.habit_id) ++ review_actions(:habit, delivery)

    v2_card(pending_header("习惯"), elements)
  end

  def render_approval(:habit, revision, {:pending, event, delivery, "habit_confirm"}) do
    {:ok, card} = render(event, delivery)

    %{
      card
      | header: %{card.header | title: text("习惯 · 待审批")},
        elements: habit_preview(revision) ++ labels(:habit, revision.habit_id) ++ card.elements
    }
    |> Map.put(:config, %{update_multi: true})
  end

  def render_approval(:fact, revision, {:terminal, decision, "fact_review"}) do
    elements =
      [text_block("事件所指修订：#{revision.revision_id}", "notation")] ++
        preview("所审正文", revision.statement, "heading-2") ++
        labels(:fact, revision.fact_id) ++ fact_link(revision.fact_id, revision.revision_id, :v2)

    v2_card(terminal_header("事实", decision), elements)
  end

  def render_approval(:habit, revision, {:terminal, decision, kind})
      when kind in ["habit_review", "habit_confirm"] do
    elements = habit_preview(revision) ++ labels(:habit, revision.habit_id)
    header = terminal_header("习惯", decision)

    if kind == "habit_review" do
      v2_card(header, elements)
    else
      %{config: %{update_multi: true}, header: header, elements: elements}
    end
  end

  defp legacy_card(type, id, change, actions) do
    %{
      header: %{title: text(type), template: "blue"},
      elements: [%{tag: "div", text: text("#{id} · #{change}")} | actions]
    }
  end

  defp skill_notice(id) do
    with true <- is_binary(id) and byte_size(id) == 36,
         {:ok, id} <- Ecto.UUID.cast(id),
         {name, summary} when is_binary(name) <- skill_content(id),
         true <- String.trim(name) != "" do
      description =
        if is_binary(summary) and String.trim(summary) != "",
          do: [text_block(summary, "normal")],
          else: []

      elements = [text_block(name, "heading-2")] ++ description ++ skill_link(id)
      {:ok, %{schema: "2.0", body: %{elements: elements}}}
    else
      _ -> {:error, :not_found}
    end
  end

  # Receipts identify a Skill, not a revision. Read both fields in one snapshot
  # and use the root name only for legacy Skills without a current revision.
  defp skill_content(id) do
    query =
      from s in Skill,
        left_join: r in SkillRevision,
        on: r.skill_id == s.id and r.id == s.current_revision_id,
        where: s.id == ^id,
        select: {s.current_revision_id, s.name, r.name, r.summary}

    case Repo.one(query) do
      {nil, name, _, _} -> {name, nil}
      {_, _, name, summary} -> {name, summary}
      nil -> nil
    end
  end

  defp skill_link(id) do
    case Application.get_env(:rinto_pmo, :reference_origin) do
      %URI{} = origin ->
        url = URI.to_string(%{origin | path: "/skills/#{id}", query: nil, fragment: nil})

        [
          %{
            tag: "button",
            type: "primary_text",
            text: text("查看详情"),
            behaviors: [%{type: "open_url", default_url: url}]
          }
        ]

      nil ->
        []
    end
  end

  defp v2_card(header, elements) do
    %{schema: "2.0", config: %{update_multi: true}, header: header, body: %{elements: elements}}
  end

  defp terminal_header(type, decision) do
    status = if decision == "confirmed", do: "已通过", else: "已拒绝"
    %{title: text("#{type} · #{status}"), template: "blue"}
  end

  defp result_identity(:fact, revision),
    do: {"事实", text_block("修订 #{revision.revision_id}", "notation")}

  defp result_identity(:habit, revision), do: {"习惯", habit_revision_line(revision)}

  defp habit_revision_line(revision),
    do: text_block("代次 #{revision.content_seq} · 修订 #{revision.revision_id}", "notation")

  defp habit_preview(revision) do
    [
      habit_revision_line(revision)
      | preview("偏好规则", revision.statement, "heading-2") ++
          preview("适用范围", revision.applies_to || "未指定", "normal")
    ]
  end

  defp labels(type, id) do
    # A revision snapshot proves the resource exists. Do not send a misleading
    # empty section on a storage error; let the delivery worker retry.
    {:ok, bindings} = Labels.list_for(type, id)

    case bindings do
      [] ->
        []

      bindings ->
        {lines, omitted} = label_lines(bindings)
        lines = if omitted > 0, do: lines ++ ["另 #{omitted} 项"], else: lines
        [text_block("标签", "notation"), text_block(Enum.join(lines, "\n"), "normal")]
    end
  end

  defp label_lines(bindings) do
    {lines, _remaining, count} =
      Enum.reduce_while(bindings, {[], @label_text_bytes, 0}, fn label, {lines, bytes, count} ->
        line = "#{label.name}：#{label.value}"
        # Allow for escaping as JSON and for the separator between items.
        cost = byte_size(Jason.encode!(line))

        if cost <= bytes do
          {:cont, {[line | lines], bytes - cost, count + 1}}
        else
          {:halt, {lines, bytes, count}}
        end
      end)

    {Enum.reverse(lines), length(bindings) - count}
  end

  defp fact_review_elements(event) do
    with {:ok, target} <- FactCardAction.candidate(event),
         {:ok, %{reviewable: true} = revision} <-
           Facts.approval(%{id: target["id"], revision_id: target["revision_id"]}) do
      {:ok, revision}
    else
      _unavailable -> :notice
    end
  end

  defp review_header(change) do
    pending_header(if change == "created", do: "新事实", else: "事实纠错")
  end

  defp pending_header(title) do
    %{
      title: text(title),
      template: "blue",
      text_tag_list: [%{tag: "text_tag", text: text("待审批"), color: "yellow"}]
    }
  end

  defp fact_preview(revision) do
    preview("待审正文", revision.statement, "heading-2") ++
      base_preview(revision.fact_id, revision.base_revision_id) ++
      preview("依据", revision.evidence || "未提供", "normal")
  end

  defp base_preview(_id, nil), do: []

  defp base_preview(id, base) do
    statement =
      case Facts.approval(%{id: id, revision_id: base}) do
        {:ok, %{statement: statement}} -> statement
        {:error, :not_found} -> "无法读取，请查看修订状态。"
      end

    "基准版正文"
    |> preview(statement, "normal")
    |> Enum.map(&Map.put(&1, :margin, "0px 0px 0px 12px"))
  end

  defp preview(label, content, size) do
    excerpt =
      if byte_size(content) <= @preview_bytes do
        content
      else
        String.byte_slice(content, 0, @preview_bytes) <> "\n（已截断）"
      end

    [text_block(label, "notation"), text_block(excerpt, size)]
  end

  defp review_actions(type, delivery) do
    button = fn action, label, style ->
      value = %{kind: "#{type}_card_action", action: action, delivery_id: delivery}

      %{
        tag: "button",
        type: style,
        text: text(label),
        behaviors: [%{type: "callback", value: value}]
      }
    end

    decisions = [
      column(button.("confirm", "审批通过", "primary_filled")),
      column(button.("reject", "审批拒绝", "default"))
    ]

    explore = button.("explorations", "发起探索", "default")
    question = %{tag: "input", name: "question", required: true, placeholder: text("填写调查问题")}
    submit = Map.merge(explore, %{name: "explore", form_action_type: "submit"})

    # JSON 2.0 allows a collapsible panel inside a form, not a form inside a panel.
    form = %{
      tag: "form",
      name: "#{type}_exploration",
      elements: [collapsed("探索 · 提出问题，不影响审批", [question, submit])]
    }

    [%{tag: "column_set", columns: decisions}, form]
  end

  defp review_footer(id, revision, payload) do
    record =
      collapsed("版本记录", [
        text_block("事实 #{id} · #{payload["change"]}", "notation"),
        fact_snapshot(payload, revision)
      ])

    columns = [
      %{tag: "column", width: "weighted", weight: 1, elements: [record]}
      | Enum.map(fact_link(id, revision, :v2), &column/1)
    ]

    %{tag: "column_set", background_style: "grey", columns: columns}
  end

  defp collapsed(title, elements) do
    %{
      tag: "collapsible_panel",
      expanded: false,
      header: %{
        title: text(title),
        icon: %{tag: "standard_icon", token: "down-small-ccm_outlined", size: "16px 16px"},
        icon_position: "left"
      },
      elements: elements
    }
  end

  defp column(element), do: %{tag: "column", width: "auto", elements: [element]}

  defp text_block(content, size),
    do: %{tag: "div", text: Map.put(text(content), :text_size, size)}

  # Retain receipt validation for callbacks from Fact cards already delivered.
  def action(%{
        type: type,
        payload: %{"resource_id" => id, "change" => change, "confirmation" => version}
      }) do
    with {:ok, operation} <- Map.fetch(@candidate_events, {type, change}),
         {:ok, version} <- version(operation, version) do
      {:ok, operation, Map.put(version, "id", id)}
    else
      _ -> :none
    end
  end

  def action(_event), do: :none

  defp fact_snapshot(payload, revision) do
    lines =
      ["事件所指修订：#{revision}"] ++
        occurrence_pointer(payload, "base_revision_id", "基准修订") ++
        occurrence_pointer(payload, "current_revision_id", "正式版") ++
        occurrence_pointer(payload, "pending_revision_id", "应审版") ++
        ["以上为事件发生时的记录，打开可查看最新审批状态。"]

    %{tag: "div", text: text(Enum.join(lines, "\n"))}
  end

  defp occurrence_pointer(payload, key, label) do
    case Map.fetch(payload, key) do
      {:ok, value} when is_binary(value) or is_nil(value) -> ["当时#{label}：#{value || "无"}"]
      _ -> []
    end
  end

  defp fact_link(id, revision, schema) do
    case Application.get_env(:rinto_pmo, :reference_origin) do
      %URI{} = origin ->
        query = URI.encode_query([{"fact", id}, {"review", revision}])
        url = URI.to_string(%{origin | path: "/facts", query: query})

        button = %{tag: "button", type: "default", text: text("查看修订状态")}

        case schema do
          :legacy ->
            [%{tag: "action", actions: [Map.put(button, :url, url)]}]

          :v2 ->
            [
              Map.merge(button, %{
                type: "primary_text",
                behaviors: [%{type: "open_url", default_url: url}]
              })
            ]
        end

      nil ->
        []
    end
  end

  defp text(content), do: %{tag: "plain_text", content: content}

  defp version(:fact_confirm, %{
         "revision_id" => revision,
         "expected_current_revision_id" => expected
       })
       when is_binary(revision) and (is_nil(expected) or is_binary(expected)),
       do: {:ok, %{"revision_id" => revision, "expected_current_revision_id" => expected}}

  defp version(operation, %{"expected_content_seq" => seq})
       when operation in [:habit_confirm, :skill_confirm] and is_integer(seq) and seq > 0,
       do: {:ok, %{"expected_content_seq" => seq}}

  defp version(_operation, _version), do: :none
end
