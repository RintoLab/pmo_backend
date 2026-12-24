defmodule RintoPMO.Requirements do
  @moduledoc """
  Hierarchical requirements, with editable drafts and retained archive history.
  """
  use RintoPMO, :context

  alias RintoPMO.{Documents, EventBus}
  alias RintoPMO.Documents.{Document, DocumentRevision}
  alias RintoPMO.Knowledge.{Label, Labels}
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Reviews.Authority

  alias RintoPMO.Requirements.{
    Body,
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
    |> Body.locate_current()
    |> filter_requirements(filters)
    |> sort_requirements(sort)
    |> paginate_requirements(filters)
    |> with_child_counts()
    |> with_stages()
    |> Body.project_current()
    |> Repo.all()
    |> Workload.load()
  end

  def checked_search(filters) do
    rows = search_requirements(filters)

    case Enum.find(rows, &is_nil(&1.title)) do
      nil -> {:ok, rows}
      req -> Body.broken(req.id)
    end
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
        order_by: [label.name, label.position, label.value, label.id]
    )
    |> Enum.map(&Label.view/1)
  end

  @spec list_labels(Ecto.UUID.t()) :: {:ok, [Labels.label()]} | {:error, :not_found}
  def list_labels(requirement_id), do: Labels.list_for(:requirement, requirement_id)

  @spec bind_label(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, Labels.label()} | {:error, :not_found | Ecto.Changeset.t()}
  def bind_label(requirement_id, label_id) do
    Labels.bind(:requirement, requirement_id, {:id, label_id})
  end

  @spec unbind_label(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, %{unbound: boolean()}} | {:error, :not_found | Ecto.Changeset.t()}
  def unbind_label(requirement_id, label_id) do
    Labels.unbind(:requirement, requirement_id, label_id)
  end

  @spec get_requirement!(UUIDv7.t()) :: Requirement.t()
  def get_requirement!(id) do
    Requirement
    |> with_child_counts()
    |> with_stages()
    |> Body.locate_current()
    |> Body.project_current()
    |> Repo.get!(id)
    |> Workload.load()
  end

  def read_requirement(id) do
    Repo.transact(fn ->
      Lifecycle.lock_tree_for_read()
      read_snapshot(id)
    end)
  end

  defp read_snapshot(id) do
    requirement =
      Requirement |> with_child_counts() |> with_stages() |> Repo.get!(id) |> Workload.load()

    with {:ok, body} <- Body.resolve(Repo, requirement, :current),
         do: {:ok, Body.project_requirement(requirement, body)}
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

  @create "tool:requirement_create"
  @update "tool:requirement_update"
  @text_fields ~w(title description)
  @preconditions ~w(base_body_revision_id expected_legacy_body)

  def create_requirement(caller, attrs) do
    Authority.write(caller, @create, fn repo, auth ->
      Lifecycle.lock_tree()

      with :ok <- fields(attrs, ~w(title description priority parent_id)),
           {:ok, input} <-
             %Requirement{}
             |> Requirement.creation_changeset(attrs)
             |> put_parent(attrs)
             |> Ecto.Changeset.apply_action(:insert),
           input = normalize_description(input, Map.has_key?(attrs, "description")),
           {:ok, d} <-
             repo.insert(%Document{
               is_native: false,
               content_format: :blocks_v2,
               status: nil,
               kind: nil
             }),
           {:ok, req} <-
             repo.insert(%{
               input
               | title: nil,
                 description: nil,
                 document_id: d.id,
                 content_source: :dedicated
             }),
           {:ok, body} <- Body.append(repo, req, d, nil, input, auth),
           {:ok, _} <- Lifecycle.record_creation(req, auth.actor_id, status_channel(caller)),
           :ok <- Estimates.clear_parent(req.parent_id),
           :ok <- record_change("requirement.created", req),
           receipt = %{
             id: req.id,
             parent_id: req.parent_id,
             body_revision_id: body.body_revision_id,
             result: "created"
           },
           {:ok, value} <- response(caller, req.id, receipt) do
        {:ok, {:changed, value, fn _auth -> true end}}
      end
    end)
    |> Guard.unwrap_error()
  end

  def update_requirement(caller, id, attrs) do
    Authority.write(caller, @update, fn repo, auth ->
      Lifecycle.lock_tree()
      current = lock_requirement!(%Requirement{id: id})

      with :ok <- editable(current),
           :ok <- fields(attrs, @text_fields ++ @preconditions ++ ["priority"]),
           {:ok, updated, outcome, revision} <- apply_update(repo, auth, current, attrs),
           receipt = update_receipt(updated, outcome, revision, attrs),
           {:ok, value} <- response(caller, updated.id, receipt) do
        needs_template =
          current.content_source == :legacy and Enum.any?(@text_fields, &Map.has_key?(attrs, &1))

        {:ok,
         {outcome, value,
          fn auth -> not needs_template or Authority.allowed?(auth, Body.current_grant()) end}}
      end
    end)
    |> Guard.unwrap_error()
  end

  defp apply_update(repo, auth, current, attrs) do
    if Enum.any?(@text_fields, &Map.has_key?(attrs, &1)) do
      update_text(repo, auth, current, attrs)
    else
      case attrs do
        %{"priority" => _} when map_size(attrs) == 1 -> update_priority(repo, current, attrs)
        _ -> invalid(:priority, "provide the priority alone or a body edit with its precondition")
      end
    end
  end

  defp update_priority(repo, current, attrs) do
    changes =
      current
      |> Ecto.Changeset.cast(attrs, [:priority], empty_values: [])
      |> Ecto.Changeset.validate_required([:priority])
      |> Ecto.Changeset.validate_inclusion(:priority, 1..5)

    with {:ok, updated} <- repo.update(changes),
         {:ok, outcome} <- record_update(current, updated),
         do: {:ok, updated, outcome, nil}
  end

  defp update_text(repo, auth, %{content_source: :legacy} = current, attrs) do
    with :ok <- Authority.need(auth, Body.current_grant()),
         {:ok, _} <- Body.resolve(repo, current, :current),
         :ok <- legacy_precondition(current, attrs),
         attrs = Web.normalize_fields(attrs, [:description]),
         {:ok, updated} <- repo.update(Requirement.changeset(current, attrs)),
         :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:description], current)),
         {:ok, outcome} <- record_update(current, updated) do
      {:ok, updated, outcome, nil}
    end
  end

  defp update_text(repo, auth, current, attrs) do
    with {:ok, base} <- dedicated_precondition(attrs),
         {:ok, d} <- Body.document(repo, current, :lock),
         {:ok, old} <- Body.resolve(repo, current, :current),
         :ok <- match_base(old.body_revision_id, base),
         previous = Body.project_requirement(current, old),
         {:ok, input} <-
           Ecto.Changeset.apply_action(Requirement.changeset(previous, attrs), :update),
         supplied_fields = Enum.filter(@text_fields, &Map.has_key?(attrs, &1)),
         input = normalize_description(input, "description" in supplied_fields),
         {:ok, revision} <-
           append_if_changed(repo, current, d, old, input, auth, supplied_fields),
         changes = Ecto.Changeset.change(current, priority: input.priority),
         changes =
           if(revision == old.body_revision_id,
             do: changes,
             else: Ecto.Changeset.force_change(changes, :updated_at, DateTime.utc_now())
           ),
         {:ok, updated} <- repo.update(changes),
         projected = %{updated | title: input.title, description: input.description},
         {:ok, outcome} <- record_update(previous, projected) do
      {:ok, updated, outcome, revision}
    end
  end

  defp append_if_changed(_repo, _req, _d, old, input, _auth, _supplied?)
       when old.title == input.title and old.description == input.description,
       do: {:ok, old.body_revision_id}

  defp append_if_changed(repo, req, d, old, input, auth, supplied?) do
    parent = %DocumentRevision{id: old.body_revision_id, document_id: d.id, blocks: old.blocks}

    with {:ok, body} <- Body.append(repo, req, d, parent, input, auth, supplied?),
         do: {:ok, body.body_revision_id}
  end

  defp normalize_description(%{description: description} = input, true)
       when is_binary(description) do
    if String.valid?(description) and :binary.match(description, <<0>>) == :nomatch,
      do: %{input | description: Web.normalize(description)},
      else: input
  end

  defp normalize_description(input, _supplied?), do: input

  defp legacy_precondition(
         current,
         %{"expected_legacy_body" => %{"title" => t, "description" => d} = values} = attrs
       )
       when is_binary(t) and is_binary(d) and map_size(values) == 2 and
              not is_map_key(attrs, "base_body_revision_id"),
       do: match_base({current.title, current.description}, {t, d})

  defp legacy_precondition(_, _),
    do: invalid(:expected_legacy_body, "provide both original values and no body revision")

  defp dedicated_precondition(%{"base_body_revision_id" => base} = attrs)
       when is_binary(base) and byte_size(base) == 36 and
              not is_map_key(attrs, "expected_legacy_body") do
    case Ecto.UUID.cast(base) do
      {:ok, id} -> {:ok, id}
      :error -> invalid_base()
    end
  end

  defp dedicated_precondition(_), do: invalid_base()

  defp invalid_base,
    do: invalid(:base_body_revision_id, "provide the read body revision and no legacy values")

  defp match_base(value, value), do: :ok
  defp match_base(_, _), do: {:error, :stale_requirement_body}

  defp response({:web, _, _}, id, receipt) do
    with {:ok, snapshot} <- read_snapshot(id), do: {:ok, {snapshot, receipt}}
  end

  defp response({:mcp, _, _, _}, _id, receipt), do: {:ok, receipt}

  defp status_channel({:web, _, _}), do: :rest
  defp status_channel({:mcp, _, _, _}), do: :mcp

  defp update_receipt(req, outcome, revision, attrs) do
    result = if(outcome == :changed, do: "updated", else: "unchanged")
    receipt = %{id: req.id, result: result}

    receipt =
      if Map.has_key?(attrs, "priority"),
        do: Map.put(receipt, :priority, req.priority),
        else: receipt

    if revision, do: Map.put(receipt, :body_revision_id, revision), else: receipt
  end

  defp fields(attrs, allowed) do
    case Map.keys(attrs) -- allowed do
      [] -> :ok
      fields -> {:error, {:validation_error, Map.new(fields, &{&1, ["is not editable"]})}}
    end
  end

  defp editable(%{archived_at: nil}), do: :ok
  defp editable(_), do: invalid(:status, "archived requirements cannot be edited")

  defp invalid(field, message), do: {:error, {:validation_error, %{field => [message]}}}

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
      [] ->
        {:ok, :unchanged}

      _ ->
        with :ok <- record_change("requirement.updated", updated, %{"changed_fields" => fields}),
             do: {:ok, :changed}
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
    |> Body.match_name(filters[:name])
    |> match_field(:priority, filters[:priority])
    |> match_status(filters[:status])
    |> match_ids(filters[:requirement_ids])
    |> RequirementLabel.filter_requirements(filters[:label_ids], filters[:label_match])
  end

  defp match_ids(query, nil), do: query
  defp match_ids(query, ids), do: where(query, [r], r.id in ^ids)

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
      "mark the requirement Done or Cancelled before archiving"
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
end
