defmodule RintoPMO.EventBus.KnowledgeCard do
  @moduledoc false

  alias RintoPMO.EventBus.FactCardAction
  alias RintoPMO.Knowledge.Facts
  alias RintoPMO.Notify.Bot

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
        delivery,
        bot
      )
      when type in @types do
    header = %{title: text(type), template: "blue"}
    revision = payload["revision_id"] || get_in(payload, ["confirmation", "revision_id"])
    summary = [%{tag: "div", text: text("事实 #{id} · #{change}")}]

    if is_binary(revision) do
      elements = summary ++ [fact_snapshot(payload, revision)]

      case fact_review_elements(event, delivery, bot) do
        [] ->
          {:ok, %{header: header, elements: elements ++ fact_link(id, revision, :legacy)}}

        review ->
          {:ok,
           %{
             schema: "2.0",
             header: header,
             body: %{elements: elements ++ review ++ fact_link(id, revision, :v2)}
           }}
      end
    else
      {:ok, %{header: header, elements: summary}}
    end
  end

  def render(
        %{type: type, payload: %{"resource_id" => id, "change" => change}} = event,
        delivery,
        _bot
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

  def render(_event, _delivery, _bot), do: {:error, :unknown_type}

  defp fact_review_elements(event, delivery, bot) do
    with {:ok, target} <- FactCardAction.candidate(event),
         {:ok, %{reviewable: true} = revision} <-
           Facts.approval(%{id: target["id"], revision_id: target["revision_id"]}),
         {:ok, secret} <- Bot.credential(bot) do
      fact_preview(revision) ++ fact_actions(delivery, target, secret)
    else
      _unavailable -> []
    end
  end

  defp fact_preview(revision) do
    [
      preview("待审正文", revision.statement),
      preview("待审依据", revision.evidence || "未提供")
    ] ++ base_preview(revision.fact_id, revision.base_revision_id)
  end

  defp base_preview(_id, nil), do: []

  defp base_preview(id, base) do
    case Facts.approval(%{id: id, revision_id: base}) do
      {:ok, %{statement: statement}} -> [preview("基准版正文", statement)]
      {:error, :not_found} -> [preview("基准版正文", "无法读取，请查看修订状态。")]
    end
  end

  defp preview(label, content) do
    excerpt =
      if byte_size(content) <= @preview_bytes do
        content
      else
        String.byte_slice(content, 0, @preview_bytes) <> "\n（已截断）"
      end

    %{tag: "div", text: text(label <> "\n" <> excerpt)}
  end

  defp fact_actions(delivery, target, secret) do
    now = System.system_time(:second)

    button = fn action, label, style ->
      value = %{
        kind: "fact_card_action",
        action: action,
        delivery_id: delivery,
        fact_id: target["id"],
        revision_id: target["revision_id"],
        base_revision_id: target["expected_current_revision_id"],
        token: FactCardAction.issue(secret, delivery, action, target, now)
      }

      %{
        tag: "button",
        type: style,
        text: text(label),
        behaviors: [%{type: "callback", value: value}]
      }
    end

    explore = button.("explorations", "探索", "default")

    [
      button.("confirm", "审批通过", "primary"),
      button.("reject", "审批拒绝", "danger"),
      %{
        tag: "form",
        name: "fact_exploration",
        elements: [
          %{tag: "input", name: "question", required: true, placeholder: text("填写调查问题")},
          Map.merge(explore, %{name: "explore", form_action_type: "submit"})
        ]
      }
    ]
  end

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
          :legacy -> [%{tag: "action", actions: [Map.put(button, :url, url)]}]
          :v2 -> [Map.put(button, :behaviors, [%{type: "open_url", default_url: url}])]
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
