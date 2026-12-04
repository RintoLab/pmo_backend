defmodule RintoPMO.Requirements do
  @moduledoc """
  Project-scoped requirements, with editable drafts and retained archive history.
  """
  use RintoPMO, :context

  alias RintoPMO.Documents.Document
  alias RintoPMO.Projects.Project
  alias RintoPMO.Requirements.{Lifecycle, Requirement, Tree, Workload}

  @spec list_requirements(
          Project.t() | :all,
          UUIDv7.t() | nil | :all,
          :created | :updated | :priority
        ) ::
          [Requirement.t()]
  def list_requirements(project, parent_id \\ nil, sort \\ :created) do
    Requirement
    |> project_scope(project)
    |> where([requirement], is_nil(requirement.archived_at))
    |> parent_scope(parent_id)
    |> sort_requirements(sort)
    |> with_child_counts()
    |> with_stages()
    |> Repo.all()
    |> Workload.load()
  end

  @spec get_requirement!(Project.t(), UUIDv7.t()) :: Requirement.t()
  def get_requirement!(%Project{id: project_id}, id) do
    Requirement
    |> with_child_counts()
    |> with_stages()
    |> preload(:project)
    |> Repo.get_by!(id: id, project_id: project_id)
    |> Workload.load()
  end

  @spec get_requirement!(UUIDv7.t()) :: Requirement.t()
  def get_requirement!(id) do
    Requirement
    |> with_child_counts()
    |> with_stages()
    |> preload(:project)
    |> Repo.get!(id)
    |> Workload.load()
  end

  @spec create_requirement(Project.t(), map()) ::
          {:ok, Requirement.t()} | {:error, Ecto.Changeset.t()}
  def create_requirement(%Project{} = project, attrs),
    do: create_requirement(project, attrs, nil, :internal)

  def create_requirement(%Project{} = project, attrs, actor_id, channel) do
    Repo.transact(fn ->
      current_project = Lifecycle.lock_project(project.id)

      changeset =
        %Requirement{project_id: project.id}
        |> Requirement.creation_changeset(attrs)
        |> validate_project(current_project)
        |> put_parent(attrs)

      with {:ok, requirement} <- Repo.insert(changeset),
           {:ok, _} <- Lifecycle.record_creation(requirement, actor_id, channel) do
        bump_parent_scope(requirement)
        {:ok, requirement}
      end
    end)
  end

  defp bump_parent_scope(%Requirement{parent_id: nil}), do: :ok

  defp bump_parent_scope(%Requirement{parent_id: parent_id}) do
    Repo.update_all(from(r in Requirement, where: r.id == ^parent_id), inc: [scope_revision: 1])
    :ok
  end

  @spec update_requirement(Requirement.t(), map()) ::
          {:ok, Requirement.t()} | {:error, Ecto.Changeset.t()}
  def update_requirement(%Requirement{} = requirement, attrs) do
    Repo.transact(fn ->
      project = Lifecycle.lock_project(requirement.project_id)
      current = lock_requirement!(requirement)

      with {:ok, updated} <-
             current
             |> Requirement.changeset(attrs)
             |> validate_project(project)
             |> validate_editable(current)
             |> revise_scope()
             |> Repo.update() do
        {:ok, get_requirement!(project, updated.id)}
      end
    end)
  end

  @spec archive_requirement(Requirement.t()) ::
          {:ok, Requirement.t()} | {:error, Ecto.Changeset.t()}
  def archive_requirement(%Requirement{} = requirement) do
    Repo.transact(fn ->
      project = Lifecycle.lock_project(requirement.project_id)
      current = lock_requirement!(requirement)

      current
      |> Ecto.Changeset.change(archived_at: current.archived_at || DateTime.utc_now())
      |> validate_project(project)
      |> validate_archivable(current)
      |> Repo.update()
    end)
  end

  defp sort_requirements(query, :created),
    do: order_by(query, [r], desc: r.inserted_at, desc: r.id)

  defp sort_requirements(query, :updated),
    do: order_by(query, [r], desc: r.updated_at, desc: r.inserted_at, desc: r.id)

  defp sort_requirements(query, :priority),
    do: order_by(query, [r], asc: r.priority, desc: r.inserted_at, desc: r.id)

  defp project_scope(query, :all), do: preload(query, :project)

  defp project_scope(query, %Project{id: project_id}),
    do: where(query, [requirement], requirement.project_id == ^project_id)

  defp parent_scope(query, :all), do: query
  defp parent_scope(query, nil), do: where(query, [requirement], is_nil(requirement.parent_id))
  defp parent_scope(query, id), do: where(query, [requirement], requirement.parent_id == ^id)

  defp with_child_counts(query) do
    counts =
      from child in Requirement,
        where: not is_nil(child.parent_id) and is_nil(child.archived_at),
        group_by: child.parent_id,
        select: %{parent_id: child.parent_id, count: count(child.id)}

    from requirement in query,
      left_join: children in subquery(counts),
      on: children.parent_id == requirement.id,
      select_merge: %{child_count: coalesce(children.count, 0)}
  end

  # Stage records the furthest document kind reached, regardless of adoption.
  # Aggregate direct documents once for the whole list, without loading bodies.
  defp with_stages(query) do
    stages =
      from document in Document,
        where: is_nil(document.archived_at) and document.kind in [:spec, :plan, :task],
        group_by: document.requirement_id,
        select: %{
          requirement_id: document.requirement_id,
          rank:
            max(
              fragment("CASE ? WHEN 'task' THEN 3 WHEN 'plan' THEN 2 ELSE 1 END", document.kind)
            )
        }

    from requirement in query,
      left_join: stage in subquery(stages),
      on: stage.requirement_id == requirement.id,
      select_merge: %{
        stage:
          fragment(
            "CASE ? WHEN 3 THEN 'task' WHEN 2 THEN 'plan' WHEN 1 THEN 'spec' END",
            stage.rank
          )
      }
  end

  # Create-only assignment keeps existing subtrees stable. A new row points
  # only to an existing row, so API callers cannot introduce a cycle.
  defp put_parent(changeset, attrs) do
    case Map.get(attrs, :parent_id, Map.get(attrs, "parent_id")) do
      nil -> changeset
      value -> resolve_parent(changeset, Ecto.UUID.cast(value))
    end
  end

  defp resolve_parent(changeset, :error),
    do: Ecto.Changeset.add_error(changeset, :parent_id, "is invalid")

  defp resolve_parent(changeset, {:ok, id}) do
    project_id = Ecto.Changeset.get_field(changeset, :project_id)

    parent =
      Repo.one(
        from requirement in Requirement,
          where: requirement.id == ^id and requirement.project_id == ^project_id,
          lock: "FOR UPDATE"
      )

    assign_parent(changeset, parent)
  end

  defp assign_parent(changeset, parent) do
    if open_parent?(parent) do
      Ecto.Changeset.put_change(changeset, :parent_id, parent.id)
    else
      Ecto.Changeset.add_error(
        changeset,
        :parent_id,
        "must have an open ancestry in this project"
      )
    end
  end

  defp open_parent?(nil), do: false

  defp open_parent?(parent) do
    [parent.project_id]
    |> Tree.load()
    |> Tree.ancestry(parent.id)
    |> Enum.all?(&Tree.open?/1)
  end

  @open Requirement.open_statuses()

  defp validate_archivable(changeset, %Requirement{archived_at: nil, status: status})
       when status in @open do
    Ecto.Changeset.add_error(
      changeset,
      :status,
      "complete or cancel the requirement before archiving"
    )
  end

  defp validate_archivable(changeset, %Requirement{archived_at: nil, id: id}) do
    children =
      from requirement in Requirement,
        where: requirement.parent_id == ^id and is_nil(requirement.archived_at)

    if Repo.exists?(children),
      do: Ecto.Changeset.add_error(changeset, :children, "archive the remaining children first"),
      else: changeset
  end

  defp validate_archivable(changeset, _requirement), do: changeset

  defp lock_requirement!(requirement) do
    Requirement
    |> where([current], current.id == ^requirement.id)
    |> lock("FOR UPDATE")
    |> Repo.one!()
  end

  defp validate_project(changeset, %Project{status: :active}), do: changeset

  defp validate_project(changeset, %Project{}) do
    Ecto.Changeset.add_error(changeset, :project_id, "is archived")
  end

  defp validate_editable(changeset, %Requirement{archived_at: nil, status: status})
       when status in @open,
       do: changeset

  defp validate_editable(changeset, %Requirement{}) do
    Ecto.Changeset.add_error(
      changeset,
      :status,
      "only open, unarchived requirements can be edited"
    )
  end

  defp revise_scope(changeset) do
    if Enum.any?([:title, :description], &Ecto.Changeset.changed?(changeset, &1)) do
      Ecto.Changeset.put_change(changeset, :scope_revision, changeset.data.scope_revision + 1)
    else
      changeset
    end
  end
end
