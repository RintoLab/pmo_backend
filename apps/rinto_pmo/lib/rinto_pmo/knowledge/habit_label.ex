defmodule RintoPMO.Knowledge.HabitLabel do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.{Fact, Label}

  @primary_key false
  schema "habit_labels" do
    belongs_to :habit, Fact, primary_key: true, where: [type: :habit]
    belongs_to :label, Label, primary_key: true
  end
end
