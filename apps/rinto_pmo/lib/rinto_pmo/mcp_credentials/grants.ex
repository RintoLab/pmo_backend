defmodule RintoPMO.MCPCredentials.Grants do
  @moduledoc """
  Presentation cells are not capabilities. Only explicit completion expands
  the occupied cells of one locked credential, against the live catalog.
  """

  @mapping_version "r8.8"
  @retired ~w(tool:document-list_labels tool:document-list_label_candidates tool:reference-resolve
              tool:fact-list_candidates tool:habit-list_candidates
              tool:skill-list tool:skill-show tool:skill-create tool:skill-export
              tool:skill-bind_label tool:skill-unbind_label
              resource_template:rinto://skill/{id} prompt:prepare_skill)
  @legacy Map.new(
            ~w(list create update archive restore document_create document_update),
            &{"tool:workset_" <> &1, "tool:draft_book-" <> &1}
          )
  @legacy_by_key Map.new(@legacy, fn {old, new} -> {new, old} end)
  @cells [
    {"document", "read",
     ~w(tool:document-list tool:document-show tool:document-get_content tool:document-list_proposals tool:document-get_proposal tool:document-list_backlinks resource_template:rinto://document/{id} resource_template:rinto://block/{id} resource_template:rinto://proposal/{id})},
    {"document", "write", ~w(tool:document-create tool:document-update_content)},
    {"document", "bind", ~w(tool:document-bind_label tool:document-unbind_label)},
    {"document", "special", ~w(tool:document-classify tool:document-pin_proposal)},
    {"document_label", "read", ~w(tool:document-get_labels)},
    {"draft_book_directory", "read", ~w(tool:draft_book-list_documents)},
    {"draft_book_document_label", "bind",
     ~w(permission:draft_book-document_label_bind permission:draft_book-document_label_unbind)},
    {"fact_document_label", "bind",
     ~w(permission:fact-document_label_bind permission:fact-document_label_unbind)},
    {"habit_document_label", "bind",
     ~w(permission:habit-document_label_bind permission:habit-document_label_unbind)},
    {"requirement_document_label", "bind",
     ~w(permission:requirement-document_label_bind permission:requirement-document_label_unbind)},
    {"case_document_label", "bind",
     ~w(permission:case-document_label_bind permission:case-document_label_unbind)},
    {"document_category", "read", ~w(tool:document-list_categories)},
    {"document_category", "bind", ~w(tool:document-set_category)},
    {"document_history", "read", ~w(tool:document-list_revisions)},
    {"document_search", "read", ~w(tool:document-search)},
    {"business_search", "read", ~w(tool:business-search)},
    {"annotation", "read",
     ~w(tool:document-list_annotations tool:document-get_annotation resource_template:rinto://annotation/{id})},
    {"annotation", "write", ~w(tool:document-create_annotation tool:document-reply_annotation)},
    {"requirement", "read", ~w(tool:requirement_list resource_template:rinto://requirement/{id})},
    {"requirement", "write", ~w(tool:requirement_create tool:requirement_update)},
    {"requirement_history", "read",
     ~w(tool:requirement-list_revisions tool:requirement-get_revision)},
    {"requirement_annotation", "read", ~w(tool:requirement-list_annotations)},
    {"requirement_annotation", "write",
     ~w(tool:requirement-create_annotation tool:requirement-reply_annotation)},
    {"requirement", "special",
     ~w(tool:requirement_transition tool:requirement_set_estimate tool:requirement-schedule tool:bind_requirement_issue)},
    {"draft_book", "read",
     ~w(tool:draft_book-list resource_template:rinto://draft_book/{id} tool:draft_book-show_document)},
    {"draft_book", "write",
     ~w(tool:draft_book-create tool:draft_book-update tool:draft_book-document_create tool:draft_book-document_update tool:draft_book-prototype_create tool:draft_book-prototype_append_files)},
    {"draft_book", "special", ~w(tool:draft_book-archive tool:draft_book-restore)},
    {"draft_book_history", "read",
     ~w(tool:draft_book-list_revisions tool:draft_book-get_revision)},
    {"draft_book_annotation", "read", ~w(tool:draft_book-list_annotations)},
    {"draft_book_annotation", "write",
     ~w(tool:draft_book-create_annotation tool:draft_book-reply_annotation)},
    {"fact", "read", ~w(tool:fact-list tool:fact-show resource_template:rinto://fact/{id})},
    {"fact_annotation", "read", ~w(tool:fact-list_annotations)},
    {"fact_annotation", "write", ~w(tool:fact-create_annotation tool:fact-reply_annotation)},
    {"fact", "write", ~w(tool:fact-register tool:fact-propose_correction)},
    {"fact", "bind", ~w(tool:fact-bind_label tool:fact-unbind_label)},
    {"fact", "special", ~w(tool:fact-confirm tool:fact-reject)},
    {"habit", "read", ~w(tool:habit-list tool:habit-show resource_template:rinto://habit/{id})},
    {"habit_annotation", "read", ~w(tool:habit-list_annotations)},
    {"habit_annotation", "write", ~w(tool:habit-create_annotation tool:habit-reply_annotation)},
    {"habit", "write", ~w(tool:habit-register tool:habit-propose_correction)},
    {"habit", "bind", ~w(tool:habit-bind_label tool:habit-unbind_label)},
    {"habit", "special", ~w(tool:habit-confirm tool:habit-reject)},
    {"case", "read",
     ~w(tool:case-list tool:case-search tool:case-show tool:case-list_revisions tool:case-get_revision resource_template:rinto://case/{id})},
    {"case", "write",
     ~w(tool:case-register tool:case-update tool:case-link_fact tool:case-unlink_fact tool:case-link_habit tool:case-unlink_habit)},
    {"case", "bind", ~w(tool:case-bind_label tool:case-unbind_label)},
    {"case", "special", ~w(tool:case-void tool:case-unvoid)},
    {"label", "read", ~w(tool:label-list)},
    {"property", "read", ~w(tool:property-list)},
    {"property", "write", ~w(tool:property-write)},
    {"attachment", "read", ~w(tool:attachment_download_url)},
    {"attachment", "write", ~w(tool:attachment-prepare_upload)},
    {"reference", "special", ~w(tool:link-convert)},
    {"planning", "read", ~w(tool:planning-calibration prompt:planning-estimate_requirement)}
  ]

  def legacy_of(key), do: Map.get(@legacy_by_key, key)
  def legacy?(key), do: Map.has_key?(@legacy, key)
  def canonical(keys), do: Enum.map(keys, &Map.get(@legacy, &1, &1))

  def catalog(entries) do
    policy = policy(Application.get_env(:rinto_pmo, :mcp_grant_policy, []))
    identities = Enum.sort(Enum.map(entries, &[&1.kind, &1.name, &1.key]))
    keys = MapSet.new(entries, & &1.key)

    cells =
      for {resource, operation, members} <- @cells,
          active = Enum.filter(members, &MapSet.member?(keys, &1)),
          active != [],
          do: %{resource: resource, operation: operation, capability_keys: active}

    membership = Enum.map(cells, &[&1.resource, &1.operation, &1.capability_keys])

    version =
      hash([
        @mapping_version,
        identities,
        membership,
        policy.mode,
        policy.generation,
        Enum.sort(policy.restricted)
      ])

    valid =
      unique?(Enum.map(entries, & &1.key)) and unique?(Enum.map(entries, &{&1.kind, &1.name})) and
        Enum.all?(entries, &valid_entry?/1) and
        unique?(Enum.flat_map(cells, & &1.capability_keys))

    %{
      valid: valid,
      keys: keys,
      policy: policy,
      metadata: %{
        catalog_version: version,
        mapping_version: @mapping_version,
        cells: cells,
        completion_enabled: valid and policy.mode == "isolated"
      }
    }
  end

  defp valid_entry?(%{key: key, kind: kind, name: name}) do
    kind in ~w(tool prompt resource resource_template permission) and is_binary(name) and
      name != "" and is_binary(key) and String.starts_with?(key, kind <> ":") and
      key not in @retired and not legacy?(key)
  end

  defp policy(opts) do
    with mode when mode in ["compat", "isolated"] <- opts[:mode],
         generation when is_binary(generation) and generation != "" <- opts[:generation],
         json when is_binary(json) <- opts[:restricted],
         {:ok, ids} when is_list(ids) <- JSON.decode(json),
         true <- Enum.all?(ids, &canonical_id?/1) and unique?(ids) do
      %{mode: mode, generation: generation, restricted: MapSet.new(ids)}
    else
      _ -> %{mode: "locked", generation: nil, restricted: MapSet.new()}
    end
  end

  defp canonical_id?(id) when is_binary(id) and byte_size(id) == 36,
    do: Ecto.UUID.cast(id) == {:ok, id}

  defp canonical_id?(_), do: false

  def project(credential, catalog) do
    keys = canonical(credential.capability_keys)
    {retired, rest} = keys |> Enum.uniq() |> Enum.sort() |> Enum.split_with(&(&1 in @retired))
    {current, unknown} = Enum.split_with(rest, &MapSet.member?(catalog.keys, &1))
    revision = Integer.to_string(credential.grant_revision)

    block =
      cond do
        not unique?(keys) ->
          "duplicate_key"

        unknown != [] ->
          "unknown_key"

        not catalog.valid or catalog.policy.mode == "locked" or
            MapSet.member?(catalog.policy.restricted, credential.id) ->
          "restricted"

        true ->
          nil
      end

    %{
      capability_keys: current,
      retired_capability_keys: retired,
      unknown_capability_keys: unknown,
      grant_revision: revision,
      write_block: block,
      baseline: hash([credential.id, credential.actor_id, revision, current, retired])
    }
  end

  def validate(request, catalog) do
    with :ok <- validate_version(request, catalog) do
      cond do
        not valid_keys?(request.capability_keys, catalog.keys) ->
          {:error, :invalid_capability_keys}

        request.legacy and request.intent == "replace" and catalog.policy.mode != "compat" ->
          {:error, :grant_blocked}

        true ->
          :ok
      end
    end
  end

  defp validate_version(request, catalog) do
    cond do
      not catalog.valid ->
        {:error, :catalog_changed}

      request.intent == "complete" and not catalog.metadata.completion_enabled ->
        {:error, :completion_disabled}

      request.legacy or request.catalog_version == catalog.metadata.catalog_version ->
        :ok

      true ->
        {:error, :catalog_changed}
    end
  end

  defp valid_keys?(keys, allowed) do
    is_list(keys) and unique?(keys) and Enum.all?(keys, &MapSet.member?(allowed, &1))
  end

  defp matches?(%{legacy: true}, _, _), do: true

  defp matches?(request, actor_id, base) do
    request.actor_id == actor_id and request.grant_revision == base.grant_revision and
      request.baseline == base.baseline
  end

  def replacement(credential, request, catalog) do
    base = project(credential, catalog)
    selected = Enum.sort(request.capability_keys)

    cond do
      base.write_block != nil or (request.legacy and base.retired_capability_keys != []) ->
        {:error, :grant_blocked}

      not matches?(request, credential.actor_id, base) ->
        {:error, :grant_conflict}

      request.intent == "complete" and
          not valid_completion?(credential.actor, base.capability_keys, selected, catalog) ->
        {:error, :invalid_completion}

      selected == base.capability_keys ->
        {:ok, :unchanged}

      true ->
        {:ok, selected ++ base.retired_capability_keys}
    end
  end

  defp valid_completion?(%{kind: :agent, source: :multica}, current, selected, catalog) do
    selected != current and selected == complete(current, catalog.metadata.cells)
  end

  defp valid_completion?(_, _, _, _), do: false

  def complete(current, cells) do
    granted = MapSet.new(current)

    cells
    |> Enum.filter(fn cell -> Enum.any?(cell.capability_keys, &MapSet.member?(granted, &1)) end)
    |> Enum.flat_map(& &1.capability_keys)
    |> Enum.concat(current)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp unique?(keys), do: Enum.uniq(keys) == keys

  defp hash(value),
    do: :crypto.hash(:sha256, JSON.encode_to_iodata!(value)) |> Base.encode16(case: :lower)
end
