defmodule RintoPMO.Requirements do
  @moduledoc """
  Hierarchical requirements, with editable drafts and retained archive history.
  """
  use RintoPMO, :context

  alias RintoPMO.{Documents, EventBus}
  alias RintoPMO.Documents.Document
  alias RintoPMO.Knowledge.{Label, Labels}
  alias RintoPMO.References.{Guard, Web}

  alias RintoPMO.Requirements.{
    Estimates,
    Lifecycle,
    MulticaIssue,
    Requirement,
    RequirementLabel,
    Tree,
    Workload
  }

  # Match Multica's workspace slug syntax; only one literal URL path segment.
  @workspace_slug_pattern ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/

  @spec list_requirements(
          UUIDv7.t() | nil | :all,
          :created | :updated | :priority
        ) ::
          [Requirement.t()]
  def list_requirements(parent_id \\ nil, sort \\ :created) do
    search_requirements(%{parent_id: parent_id, sort: sort})
  end

  @doc "Lists only matching requirements, applying pagination after all filters and sorting."
  @spec search_requirements(map()) :: [Requirement.t()]
  def search_requirements(%{parent_id: parent_id, sort: sort} = filters) do
    parent_id
    |> list_scope()
    |> filter_requirements(filters)
    |> sort_requirements(sort)
    |> paginate_requirements(filters)
    |> with_child_counts()
    |> with_stages()
    |> Repo.all()
    |> Workload.load()
  end

  @doc "Lists catalogue K/V pairs bound to unarchived requirements in the requested list scope."
  @spec list_label_candidates(UUIDv7.t() | nil | :all) :: [Labels.label()]
  def list_label_candidates(parent_id) do
    scope = list_scope(parent_id) |> select([r], r.id)

    Repo.all(
      from label in Label,
        as: :label,
        where:
          exists(
            from binding in RequirementLabel,
              where:
                binding.label_id == parent_as(:label).id and
                  binding.requirement_id in subquery(scope)
          ),
        order_by: [label.name, label.value, label.id]
    )
    |> Enum.map(&Label.view/1)
  end

  @spec list_labels(Ecto.UUID.t()) :: {:ok, [Labels.label()]} | {:error, :not_found}
  def list_labels(requirement_id), do: Labels.list_for(:requirement, requirement_id)

  @spec bind_label(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, Labels.label()} | {:error, :not_found | Ecto.Changeset.t()}
  def bind_label(requirement_id, label_id) do
    change_label_binding(requirement_id, fn ->
      Labels.bind(:requirement, requirement_id, {:id, label_id})
    end)
  end

  @spec unbind_label(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, %{unbound: boolean()}} | {:error, :not_found | Ecto.Changeset.t()}
  def unbind_label(requirement_id, label_id) do
    change_label_binding(requirement_id, fn ->
      Labels.unbind(:requirement, requirement_id, label_id)
    end)
  end

  defp change_label_binding(requirement_id, change) do
    Repo.transact(fn ->
      with %Requirement{} = requirement <- Repo.get(Requirement, requirement_id),
           :ok <- lock_editable_requirement(requirement) do
        change.()
      else
        nil -> {:error, :not_found}
        {:error, _} = error -> error
      end
    end)
  end

  defp lock_editable_requirement(requirement) do
    Lifecycle.lock_tree_for_read()
    current = lock_requirement!(requirement)

    changeset =
      current
      |> Ecto.Changeset.change()
      |> validate_editable(current)

    if changeset.valid?, do: :ok, else: {:error, changeset}
  end

  @spec get_requirement!(UUIDv7.t()) :: Requirement.t()
  def get_requirement!(id) do
    Requirement
    |> with_child_counts()
    |> with_stages()
    |> Repo.get!(id)
    |> Workload.load()
  end

  @doc "Returns direct outbound document references for the requirement's current reading view."
  @spec list_document_references(UUIDv7.t()) ::
          {:ok, [Documents.reference_summary()]} | {:error, :not_found | :internal_server_error}
  def list_document_references(id) do
    case Repo.get(Requirement, id) do
      nil -> {:error, :not_found}
      requirement -> Documents.list_requirement_references(requirement)
    end
  end

  @doc "Returns the issue references directly registered against the given requirement."
  @spec list_multica_issues(Requirement.t()) :: [MulticaIssue.t()]
  def list_multica_issues(%Requirement{id: id}) do
    Repo.all(
      from issue in MulticaIssue,
        where: issue.requirement_id == ^id,
        order_by: issue.issue_id
    )
  end

  @doc """
  Registers a Multica issue reference locally, without contacting Multica.

  The first registration of the pair records the workspace. A retry does not
  replace that workspace or add another binding.
  """
  @spec bind_requirement_issue(term(), term(), term()) ::
          {:ok, %{requirement_id: Ecto.UUID.t(), issue_id: Ecto.UUID.t()}}
          | {:error, :not_found}
          | {:error, :bad_request | :validation_error, map()}
  def bind_requirement_issue(requirement_id, issue_id, workspace_slug) do
    with {:ok, requirement_id} <- cast_binding_id(requirement_id, :requirement_id),
         {:ok, issue_id} <- cast_binding_id(issue_id, :issue_id),
         :ok <- validate_workspace_slug(workspace_slug) do
      transact_issue_binding(
        %{requirement_id: requirement_id, issue_id: issue_id},
        workspace_slug
      )
    end
  end

  @spec create_requirement(map()) ::
          {:ok, Requirement.t()}
          | {:error, Ecto.Changeset.t() | :admission_unavailable}
          | {:error, atom(), map()}
  def create_requirement(attrs),
    do: create_requirement(attrs, nil, :internal)

  def create_requirement(attrs, actor_id, channel) do
    attrs = Web.normalize_fields(attrs, [:description])

    Repo.transact(fn repo ->
      Lifecycle.lock_tree()

      with {:ok, requirement} <-
             %Requirement{}
             |> Requirement.creation_changeset(attrs)
             |> put_parent(attrs)
             |> repo.insert(),
           :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:description])),
           {:ok, _} <- Lifecycle.record_creation(requirement, actor_id, channel),
           :ok <- Estimates.clear_parent(requirement.parent_id),
           :ok <- record_change("requirement.created", requirement) do
        {:ok, requirement}
      end
    end)
    |> Guard.unwrap_error()
  end

  @spec update_requirement(Requirement.t(), map()) ::
          {:ok, Requirement.t()}
          | {:error, Ecto.Changeset.t() | :admission_unavailable}
          | {:error, atom(), map()}
  def update_requirement(%Requirement{} = requirement, attrs) do
    attrs = Web.normalize_fields(attrs, [:description])

    Repo.transact(fn repo ->
      Lifecycle.lock_tree()
      current = lock_requirement!(requirement)

      with {:ok, updated} <-
             current
             |> Requirement.changeset(attrs)
             |> validate_editable(current)
             |> repo.update(),
           :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:description], current)),
           :ok <- record_update(current, updated) do
        {:ok, get_requirement!(updated.id)}
      end
    end)
    |> Guard.unwrap_error()
  end

  @spec archive_requirement(Requirement.t()) ::
          {:ok, Requirement.t()} | {:error, Ecto.Changeset.t() | :admission_unavailable}
  def archive_requirement(%Requirement{} = requirement) do
    Repo.transact(fn ->
      Lifecycle.lock_tree()
      current = lock_requirement!(requirement)

      case current do
        %Requirement{archived_at: nil} -> archive(current)
        %Requirement{} -> {:ok, current}
      end
    end)
  end

  defp archive(current) do
    with {:ok, archived} <-
           current
           |> Ecto.Changeset.change(archived_at: DateTime.utc_now())
           |> validate_archivable(current)
           |> Repo.update(),
         :ok <- record_change("requirement.archived", archived) do
      {:ok, archived}
    end
  end

  defp record_update(current, updated) do
    fields =
      for field <- [:description, :priority, :title],
          Map.fetch!(current, field) != Map.fetch!(updated, field),
          do: Atom.to_string(field)

    case fields do
      [] -> :ok
      _ -> record_change("requirement.updated", updated, %{"changed_fields" => fields})
    end
  end

  defp record_change(type, requirement, details \\ %{}) do
    EventBus.record_requirement_change(
      type,
      Map.merge(
        %{"requirement_id" => requirement.id, "parent_id" => requirement.parent_id},
        details
      )
    )
  end

  defp transact_issue_binding(binding, workspace_slug) do
    case Repo.transact(fn -> persist_issue_binding(binding, workspace_slug) end) do
      {:error, {:archived, field}} -> {:error, :validation_error, %{field => ["is archived"]}}
      result -> result
    end
  end

  defp persist_issue_binding(%{requirement_id: requirement_id} = binding, workspace_slug) do
    case binding_lifecycle(requirement_id) do
      nil ->
        {:error, :not_found}

      %Requirement{archived_at: nil} ->
        Repo.insert_all(MulticaIssue, [Map.put(binding, :workspace_slug, workspace_slug)],
          conflict_target: [:requirement_id, :issue_id],
          on_conflict: :nothing
        )

        {:ok, binding}

      %Requirement{} ->
        retry_archived_binding(binding)
    end
  end

  # Concurrent bindings use shared row locks and arbitrate on the composite
  # key. Archival takes an exclusive lock on the same row.
  defp binding_lifecycle(id) do
    Repo.one(from requirement in Requirement, where: requirement.id == ^id, lock: "FOR SHARE")
  end

  defp retry_archived_binding(binding) do
    if Repo.exists?(where(MulticaIssue, ^Map.to_list(binding))),
      do: {:ok, binding},
      else: {:error, {:archived, :requirement_id}}
  end

  defp cast_binding_id(value, field) do
    # Ecto also accepts raw 16-byte values; this contract takes textual UUIDs.
    with true <- is_binary(value) and byte_size(value) == 36,
         {:ok, uuid} <- Ecto.UUID.cast(value) do
      {:ok, uuid}
    else
      _ -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end

  defp validate_workspace_slug(slug) do
    if is_binary(slug) and Regex.match?(@workspace_slug_pattern, slug),
      do: :ok,
      else: {:error, :bad_request, %{workspace_slug: ["is invalid"]}}
  end

  defp list_scope(parent_id) do
    Requirement
    |> where([requirement], is_nil(requirement.archived_at))
    |> parent_scope(parent_id)
  end

  defp filter_requirements(query, filters) do
    query
    |> match_name(filters[:name])
    |> match_field(:priority, filters[:priority])
    |> match_status(filters[:status])
    |> match_ids(filters[:requirement_ids])
    |> RequirementLabel.filter_requirements(filters[:label_ids], filters[:label_match])
  end

  defp match_ids(query, nil), do: query
  defp match_ids(query, ids), do: where(query, [r], r.id in ^ids)

  defp match_name(query, nil), do: query

  defp match_name(query, name) do
    where(query, [r], fragment("strpos(lower(?), lower(?)) > 0", r.title, ^name))
  end

  defp match_status(query, values) when is_list(values),
    do: where(query, [r], r.status in ^values)

  defp match_status(query, value), do: match_field(query, :status, value)

  defp match_field(query, _field, nil), do: query
  defp match_field(query, field, value), do: where(query, [r], field(r, ^field) == ^value)

  defp paginate_requirements(query, %{limit: limit, offset: offset}) when is_integer(limit),
    do: query |> limit(^limit) |> offset(^offset)

  defp paginate_requirements(query, _filters), do: query

  defp sort_requirements(query, :created),
    do: order_by(query, [r], desc: r.inserted_at, desc: r.id)

  defp sort_requirements(query, :updated),
    do: order_by(query, [r], desc: r.updated_at, desc: r.inserted_at, desc: r.id)

  defp sort_requirements(query, :priority),
    do: order_by(query, [r], asc: r.priority, desc: r.inserted_at, desc: r.id)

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
    parent =
      Repo.one(
        from requirement in Requirement,
          where: requirement.id == ^id,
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
        "must have an open ancestry"
      )
    end
  end

  defp open_parent?(nil), do: false

  defp open_parent?(parent) do
    Tree.load()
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
end
