defmodule RintoPMO.Knowledge.HabitLabels do
  @moduledoc "Habit bindings in the shared label catalogue."

  alias RintoPMO.Knowledge.Labels

  @type label :: Labels.label()
  @type selector :: Labels.selector()

  defdelegate list(), to: Labels
  defdelegate cleanup(execute), to: Labels
  def list_for_habit(id), do: Labels.list_for(:habit, id)
  def bind(id, selector), do: Labels.bind(:habit, id, selector)
  def unbind(id, label_id), do: Labels.unbind(:habit, id, label_id)
end
