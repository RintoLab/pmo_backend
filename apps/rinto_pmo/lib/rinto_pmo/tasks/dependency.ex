defmodule RintoPMO.Tasks.Dependency do
  @moduledoc """
  One edge of "this cannot start until that is done".

  `task_id` waits; `depends_on_id` is what it waits for. See the
  `20260824120000_create_task_dependencies` migration for why the edge points
  at the prerequisite and why this is not a `RintoPMO.Links` row.

  A prerequisite may belong to another requirement. Dependencies follow
  the work, not its position in the requirement hierarchy.
  """

  use RintoPMO, :schema

  alias RintoPMO.Tasks.Task

  @type t :: %__MODULE__{}

  schema "task_dependencies" do
    belongs_to :task, Task
    belongs_to :depends_on, Task

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:task_id, :depends_on_id])
    |> validate_required([:task_id, :depends_on_id])
    |> foreign_key_constraint(:task_id)
    |> foreign_key_constraint(:depends_on_id)
    |> unique_constraint([:task_id, :depends_on_id])
    |> check_constraint(:depends_on_id,
      name: :task_dependencies_no_self_edge_check,
      message: "a task cannot depend on itself"
    )
  end
end
