defmodule RintoPMO.EventBus.KnowledgeCard do
  @moduledoc false

  alias RintoPMO.EventBus.FactCardAction
  alias RintoPMO.Knowledge.Facts

  # Cap each excerpt so all three still fit alongside the card's controls,
  # even when JSON must escape characters in the original text.
  @preview_bytes 1_200
  @types RintoPMO.EventBus.knowledge_types()
  @candidate_events %{
    {"habit.created", "created"} => :habit_confirm,
    {"habit.updated", "edited"} => :habit_confirm,
    {"habit.updated", "corrected"} => :habit_confirm,
    {"fact.created", "created"} => :fact_confirm,
    {"fact.updated", "corrected"} => :fact_confirm,
    {"skill.created", "created"} => :skill_confirm,
    {"skill.updated", "edited"} => :skill_confirm
  }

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
        {:ok, render_approval(:fact, snapshot, {:pending, event, delivery})}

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
    card = %{
      header: %{title: text(type), template: "blue"},
      elements: [%{tag: "div", text: text("#{id} · #{change}")}]
    }

    case action(event) do
      {:ok, operation, params} ->
        value = %{
          "kind" => "knowledge_confirm",
          "operation" => Atom.to_string(operation),
          "delivery_id" => delivery,
          "params" => params
        }

        button = %{tag: "button", type: "primary", text: text("确认此版本"), value: value}
        {:ok, Map.update!(card, :elements, &(&1 ++ [%{tag: "action", actions: [button]}]))}

      :none ->
        {:ok, card}
    end
  end

  def render(_event, _delivery), do: {:error, :unknown_type}

  def render_approval(:fact, revision, {:pending, event, delivery}) do
    review = fact_preview(revision) ++ [%{tag: "hr"} | fact_actions(delivery)]
    footer = review_footer(revision.fact_id, revision.revision_id, event.payload)

    %{
      schema: "2.0",
      config: %{update_multi: true},
      header: review_header(event.payload["change"]),
      body: %{elements: review ++ [%{tag: "hr"}, footer]}
    }
  end

  def render_approval(:habit, _revision, {:pending, event, delivery}) do
    {:ok, card} = render(event, delivery)
    Map.put(card, :config, %{update_multi: true})
  end

  def render_approval(type, revision, {:terminal, decision}) do
    status = if decision == "confirmed", do: "已通过", else: "已拒绝"
    header = %{title: text("#{type_label(type)} · #{status}"), template: "blue"}

    case type do
      :fact ->
        elements =
          [text_block("事件所指修订：#{revision.revision_id}", "notation")] ++
            fact_link(revision.fact_id, revision.revision_id, :v2)

        %{
          schema: "2.0",
          config: %{update_multi: true},
          header: header,
          body: %{elements: elements}
        }

      :habit ->
        body = "习惯 #{revision.habit_id} · 修订 #{revision.revision_id} · 版本 #{revision.content_seq}"

        %{
          config: %{update_multi: true},
          header: header,
          elements: [%{tag: "div", text: text(body)}]
        }
    end
  end

  defp type_label(:fact), do: "事实"
  defp type_label(:habit), do: "习惯"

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
    title = if change == "created", do: "新事实", else: "事实纠错"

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

  defp fact_actions(delivery) do
    button = fn action, label, style ->
      value = %{kind: "fact_card_action", action: action, delivery_id: delivery}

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
      name: "fact_exploration",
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
