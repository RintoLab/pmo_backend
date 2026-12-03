defmodule RintoPMO.EventBus.KnowledgeCard do
  @moduledoc false

  @types RintoPMO.EventBus.knowledge_types()
  @candidate_events %{
    {"habit.created", "created"} => :habit_confirm,
    {"habit.updated", "edited"} => :habit_confirm,
    {"fact.created", "created"} => :fact_confirm,
    {"fact.updated", "corrected"} => :fact_confirm,
    {"skill.created", "created"} => :skill_confirm,
    {"skill.updated", "edited"} => :skill_confirm
  }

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
