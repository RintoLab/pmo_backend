defmodule RintoPMO.Knowledge.Approval do
  @moduledoc false

  alias RintoPMO.Knowledge.{Facts, HabitManagement, RevisionWrites}
  alias RintoPMO.Reviews.Authority

  def submit(caller, type, action, attrs, audit) do
    authorized(caller, "tool:#{type}-#{action}", fn -> decide(type, action, attrs, audit) end)
  end

  def submit_habit_sequence(caller, attrs, audit) do
    authorized(caller, "tool:habit-confirm", fn -> decide_habit_sequence(attrs, audit) end)
  end

  def material({:web, _, _} = caller, type, attrs) do
    with {:ok, _auth} <- Authority.read(caller),
         {:ok, view} <- original_material(type, attrs),
         {:ok, _auth} <- Authority.read(caller) do
      live? = view.reviewable and view.base_revision_id == view.current_revision_id

      {:ok, Map.merge(view, %{type: type, id: attrs.id, can_confirm: live?, can_reject: live?})}
    end
  end

  defp original_material(:fact, attrs), do: Facts.approval(attrs)
  defp original_material(:habit, attrs), do: HabitManagement.approval(attrs)

  # Callers in the card adapter already hold the original channel's locks.
  def decide(type, action, attrs, audit) do
    case RevisionWrites.decide_revision(type, action, attrs, audit) do
      {:ok, %{replayed: replayed, status: status} = result} ->
        key = if type == :fact, do: :fact_id, else: :habit_id

        receipt =
          result
          |> Map.take([key, :revision_id])
          |> Map.put(:status, if(replayed, do: "already_processed", else: status))

        outcome(replayed, receipt)

      {:error, {code, _details}}
      when code in [:fact_revision_conflict, :habit_revision_conflict] ->
        {:error, code}

      error ->
        error
    end
  end

  def decide_habit_sequence(attrs, audit) do
    case HabitManagement.confirm(attrs, audit) do
      {:ok, %{status: status} = result} -> outcome(status == "already_confirmed", result)
      {:error, {:knowledge_content_conflict, _seq}} -> {:error, :knowledge_content_conflict}
      {:error, {:habit_revision_conflict, _details}} -> {:error, :habit_revision_conflict}
      error -> error
    end
  end

  defp authorized(caller, key, decide) do
    Authority.write(caller, key, fn _repo, _auth ->
      with {:ok, {outcome, receipt}} <- decide.() do
        {:ok, {outcome, receipt, fn _auth -> true end}}
      end
    end)
  end

  defp outcome(false, receipt), do: {:ok, {:changed, receipt}}
  defp outcome(true, receipt), do: {:ok, {:unchanged, receipt}}
end
