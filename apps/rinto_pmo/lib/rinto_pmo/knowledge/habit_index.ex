defmodule RintoPMO.Knowledge.HabitIndex do
  @moduledoc false

  alias RintoPMO.Knowledge.FactIndex

  def fill, do: FactIndex.fill(:habit)
end
