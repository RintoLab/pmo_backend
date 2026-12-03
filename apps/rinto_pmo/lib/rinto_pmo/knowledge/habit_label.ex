defmodule RintoPMO.Knowledge.HabitLabel do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.{Habit, Label}

  @primary_key false
  schema "habit_labels" do
    belongs_to :habit, Habit, primary_key: true
    belongs_to :label, Label, primary_key: true
  end
end
