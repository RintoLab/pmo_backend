defmodule RintoPMO.EventBus.KnowledgeCard do
  @moduledoc false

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
        },
        _delivery
      )
      when type in @types do
    elements = [%{tag: "div", text: text("事实 #{id} · #{change}")}]
    revision = payload["revision_id"] || get_in(payload, ["confirmation", "revision_id"])

    elements =
      if is_binary(revision) do
        elements ++ [fact_snapshot(payload, revision)] ++ fact_link(id, revision)
      else
        elements
      end

    {:ok, %{header: %{title: text(type), template: "blue"}, elements: elements}}
  end

  def render(%{type: type, payload: %{"resource_id" => id, "change" => change}} = event, delivery)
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

  defp fact_link(id, revision) do
    case Application.get_env(:rinto_pmo, :reference_origin) do
      %URI{} = origin ->
        query = URI.encode_query([{"fact", id}, {"review", revision}])
        url = URI.to_string(%{origin | path: "/facts", query: query})

        [
          %{
            tag: "action",
            actions: [%{tag: "button", type: "primary", text: text("查看修订状态"), url: url}]
          }
        ]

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
