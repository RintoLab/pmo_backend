defmodule RintoPMOWeb.KnowledgeAPI do
  @moduledoc false

  alias FastestMCP.Transport.Serializer
  alias RintoPMO.Knowledge.{FactIndex, Facts, Habits, Input, Labels, Skills}
  alias RintoPMOWeb.MCP.Schema

  @fact_text {:nonblank, 8_192}
  @evidence {:nonblank, 65_536}
  @request_id {:nonblank, 128}
  @label_name {:nonblank, 128}
  @label_value {:nonblank, 256}
  @revision [id: :id, revision_id: :id]
  @sequence {:integer, 1..9_007_199_254_740_991}
  @label_ops [:habit_label_list, :skill_label_list, :fact_label_list]
  @label_binds [:habit_label_bind, :skill_label_bind, :fact_label_bind]
  @label_unbinds [:habit_label_unbind, :skill_label_unbind, :fact_label_unbind]

  def fields(:habit_register) do
    [
      body: {:nonblank, config(:habit_body_bytes)},
      reference: optional({:text, config(:habit_reference_bytes)}),
      request_id: @request_id,
      source: optional({:nonblank, 2_048})
    ]
  end

  def fields(:habit_list) do
    list_filters() ++
      [q: optional({:nonblank, 4_096}), view: optional({:enum, ~w(management effective)})]
  end

  def fields(:habit_show), do: [id: :id]

  def fields(operation) when operation in [:habit_skill_read, :fact_skill_read],
    do: [label_id: optional(:id), q: optional({:nonblank, 4_096})]

  def fields(:habit_archive), do: [ids: :ids, skill_id: optional(:id)]
  def fields(:habit_confirm), do: [id: :id, expected_content_seq: @sequence]

  def fields(:habit_update),
    do: fields(:habit_confirm) ++ [body: {:nonblank, config(:habit_body_bytes)}]

  def fields(:label_list), do: []
  def fields(:label_create), do: [name: @label_name, value: @label_value]
  def fields(operation) when operation in @label_ops, do: [id: :id]

  def fields(operation) when operation in @label_binds,
    do: [id: :id, label_id: :id, request_id: optional(@request_id)]

  def fields(operation) when operation in @label_unbinds, do: [id: :id, label_id: :id]

  def fields(:label_cleanup), do: [execute: {:default, :boolean, false}]

  def fields(:skill_submit) do
    [
      name: {:nonblank, 512},
      body: {:nonblank, config(:habit_body_bytes)},
      sources: :skill_sources,
      request_id: @request_id
    ]
  end

  def fields(:skill_update),
    do: fields(:skill_confirm) ++ Keyword.delete(fields(:skill_submit), :request_id)

  def fields(:skill_confirm), do: [id: :id, expected_content_seq: @sequence]

  def fields(:skill_review_source),
    do: fields(:skill_confirm) ++ [habit_id: :id, habit_content_seq: @sequence]

  def fields(:skill_list),
    do: [label_id: optional(:id), include_pending: {:default, :boolean, false}]

  def fields(:skill_show), do: [id: :id, include_pending: {:default, :boolean, false}]

  def fields(:fact_register) do
    [
      subject: {:nonblank, 512},
      applies_to: optional({:text, 1_024}),
      statement: @fact_text,
      evidence: optional({:text, 65_536}),
      request_id: @request_id
    ]
  end

  def fields(:fact_list), do: fields(:habit_list)
  def fields(:fact_show), do: [id: :id]

  def fields(operation) when operation in [:fact_search, :habit_search],
    do: [label_id: optional(:id), q: {:nonblank, 4_096}, limit: {:default, {:integer, 1..50}, 10}]

  def fields(:fact_propose_correction) do
    [
      id: :id,
      base_revision_id: {:nullable, :id},
      statement: @fact_text,
      evidence: @evidence,
      request_id: @request_id
    ]
  end

  def fields(:fact_confirm), do: @revision ++ [expected_current_revision_id: {:nullable, :id}]
  def fields(:fact_archive), do: [ids: :ids]
  def fields(:fact_retry_embedding), do: @revision

  def call(operation, params, audit, transport) do
    with {:ok, input} <- parse(params, fields(operation, transport)) do
      operation |> execute(input, audit, transport) |> error_details()
    end
  end

  defp error_details({:error, {:fact_revision_conflict, current}}),
    do: {:error, :fact_revision_conflict, %{current_revision_id: current}}

  defp error_details({:error, {:knowledge_content_conflict, current}}),
    do: {:error, :knowledge_content_conflict, %{current_content_seq: current}}

  defp error_details(result), do: result

  def schema(operation) do
    specs = fields(operation)
    properties = Map.new(specs, fn {key, spec} -> {to_string(key), shape(spec, key)} end)

    required =
      for {key, spec} <- specs, not match?({:default, _, _}, spec), do: to_string(key)

    properties
    |> Schema.object(required)
    |> constrain_schema(operation)
  end

  defp constrain_schema(schema, :label_cleanup),
    do: put_in(schema, ["properties", "execute", "default"], false)

  defp constrain_schema(schema, _operation), do: schema

  # Legacy observation and project-scoped routes remain narrow until the
  # coordinated frontend cutover. They do not define the MCP input contract.
  defp fields(:habit_label_bind, :http),
    do: [
      id: :id,
      label_id: optional(:id),
      name: optional(@label_name),
      value: optional(@label_value)
    ]

  defp fields(:skill_record, :http),
    do: [name: {:nonblank, 512}, artifact_ref: {:nonblank, 1_024}, habit_ids: :ids]

  defp fields(:skill_list, :http), do: []
  defp fields(:skill_show, :http), do: [id: :id]

  defp fields(operation, :http) when operation in [:habit_list, :fact_library_list],
    do: list_filters()

  defp fields(:legacy_fact_confirm, :http), do: [project_id: :id] ++ fields(:fact_confirm)

  defp fields(:fact_list, :http),
    do: [
      project_id: :id,
      state: optional({:enum, ~w(pending confirmed)}),
      archived: optional(:boolean)
    ]

  defp fields(:fact_search, :http),
    do: [project_id: :id] ++ Keyword.delete(fields(:fact_search), :label_id)

  defp fields(operation, :http)
       when operation in [
              :fact_register,
              :fact_show,
              :fact_propose_correction,
              :fact_archive,
              :fact_retry_embedding
            ],
       do: [project_id: :id] ++ fields(operation)

  defp fields(operation, _transport), do: fields(operation)

  defp parse(params, specs) do
    known = Map.new(specs, fn {key, _spec} -> {to_string(key), key} end)
    attrs = Map.new(params, fn {key, value} -> {Map.get(known, key, key), value} end)
    Input.parse(attrs, specs)
  end

  defp list_filters do
    [confirmed: optional(:boolean), archived: optional(:boolean), label_id: optional(:id)]
  end

  defp optional(spec), do: {:default, {:nullable, spec}, nil}

  defp shape({:default, spec, _default}, key), do: shape(spec, key)
  defp shape({:nullable, spec}, key), do: Schema.nullable(shape(spec, key))

  defp shape({kind, max}, key) when kind in [:text, :nonblank] do
    Schema.string("#{description(key)} (maximum #{max} UTF-8 bytes).")
  end

  defp shape(:id, key), do: Schema.uuid(description(key))

  defp shape(:ids, key),
    do: Schema.array(description(key), Schema.uuid("Record ID."), min_items: 1)

  defp shape(:skill_sources, key) do
    specs = Input.skill_source_fields()
    properties = Map.new(specs, fn {field, spec} -> {to_string(field), shape(spec, field)} end)
    Schema.array(description(key), Schema.object(properties, Map.keys(properties)))
  end

  defp shape(:boolean, key), do: Schema.boolean(description(key), nil)

  defp shape({:integer, first..last//1}, key),
    do: Schema.integer(description(key), minimum: first, maximum: last)

  defp shape({:enum, values}, key), do: Schema.enum(description(key), values)

  defp description(:id), do: "The record ID."
  defp description(:ids), do: "IDs to archive."
  defp description(:habit_ids), do: "Source habit IDs."
  defp description(:label_id), do: "Stable label UUID."
  defp description(:execute), do: "Set true to delete labels after rechecking bindings."
  defp description(:body), do: "The Markdown rule agents should execute."
  defp description(:reference), do: "Supporting material kept in the habit detail."
  defp description(:source), do: "Caller-supplied issue or comment reference."
  defp description(:request_id), do: "Client-generated idempotency key."
  defp description(:artifact_ref), do: "Stable reference to the published artifact."
  defp description(:project_id), do: "The PMO project UUID."

  defp description(:base_revision_id),
    do: "The fact's current revision used as the correction base."

  defp description(:q), do: "The semantic search query."

  defp description(:view),
    do: "Management entries (default without q), or effective content only (default with q)."

  defp description(:limit), do: "Maximum results. Defaults to 10."
  defp description(:applies_to), do: "Applicable version or condition."
  defp description(:state), do: "Filter facts by current confirmation or pending revision."
  defp description(key), do: key |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp execute(:habit_register, attrs, audit, _transport), do: Habits.register(attrs, audit)
  defp execute(:habit_list, attrs, _audit, :http), do: {:ok, Habits.list(attrs)}
  defp execute(:habit_list, attrs, _audit, :mcp), do: list_knowledge(:habit, attrs)
  defp execute(:habit_show, attrs, _audit, _transport), do: Habits.show(attrs.id)

  defp execute(:habit_skill_read, attrs, _audit, transport),
    do:
      within_budget(Habits.temporary_skill(attrs.label_id, attrs.q), transport, :skill_too_large)

  defp execute(:fact_skill_read, attrs, _audit, transport),
    do:
      within_budget(
        FactIndex.temporary_skill(attrs.label_id, attrs.q),
        transport,
        :skill_too_large
      )

  defp execute(:habit_search, attrs, _audit, :mcp), do: Habits.search(attrs)
  defp execute(:habit_update, attrs, audit, :mcp), do: Habits.update(attrs, audit)
  defp execute(:habit_archive, attrs, audit, _transport), do: Habits.archive(attrs, audit)
  defp execute(:habit_confirm, attrs, audit, _transport), do: Habits.confirm(attrs, audit)
  defp execute(:label_list, _attrs, _audit, _transport), do: {:ok, Labels.list()}
  defp execute(:label_create, attrs, _audit, :mcp), do: Labels.create(attrs.name, attrs.value)

  defp execute(operation, attrs, _audit, _transport) when operation in @label_ops,
    do: Labels.list_for(label_target(operation), attrs.id)

  defp execute(operation, attrs, audit, :mcp) when operation in @label_binds,
    do:
      Labels.bind(
        label_target(operation),
        attrs.id,
        {:id, attrs.label_id},
        Map.put(audit, :request_id, attrs.request_id)
      )

  defp execute(:habit_label_bind, attrs, audit, :http) do
    with {:ok, selector} <- label_selector(attrs),
         do: Labels.bind(:habit, attrs.id, selector, audit)
  end

  defp execute(operation, attrs, audit, _transport) when operation in @label_unbinds,
    do: Labels.unbind(label_target(operation), attrs.id, attrs.label_id, audit)

  defp execute(:label_cleanup, attrs, _audit, :mcp), do: Labels.cleanup(attrs.execute)

  defp execute(:skill_record, attrs, audit, :http), do: Habits.record_skill(attrs, audit)
  defp execute(:skill_submit, attrs, audit, :mcp), do: Skills.submit(attrs, audit)
  defp execute(:skill_update, attrs, audit, :mcp), do: Skills.update(attrs, audit)
  defp execute(:skill_review_source, attrs, audit, :mcp), do: Skills.review_source(attrs, audit)
  defp execute(:skill_confirm, attrs, audit, _transport), do: Skills.confirm(attrs, audit)

  defp execute(:skill_list, _attrs, _audit, :http), do: {:ok, Skills.list(nil, true)}

  defp execute(:skill_list, attrs, _audit, :mcp),
    do: {:ok, Skills.list(attrs.label_id, attrs.include_pending)}

  defp execute(:skill_show, attrs, _audit, :http), do: Habits.show_skill(attrs.id)
  defp execute(:skill_show, attrs, _audit, :mcp), do: Skills.show(attrs.id, attrs.include_pending)

  defp execute(:fact_register, attrs, audit, _transport), do: Facts.register(attrs, audit)
  defp execute(:fact_list, attrs, _audit, :http), do: Facts.list(attrs)
  defp execute(:fact_list, attrs, _audit, :mcp), do: list_knowledge(:fact, attrs)
  defp execute(:fact_library_list, attrs, _audit, :http), do: Facts.list_library(attrs)
  defp execute(:fact_show, attrs, _audit, :http), do: Facts.show(attrs)

  defp execute(:fact_show, attrs, _audit, :mcp) do
    with {:ok, fact} <- Facts.show(attrs), do: {:ok, Map.delete(fact, :project_id)}
  end

  defp execute(:fact_search, attrs, _audit, _transport), do: Facts.search(attrs)

  defp execute(:fact_propose_correction, attrs, audit, _transport),
    do: Facts.propose(attrs, audit)

  defp execute(operation, attrs, audit, _transport)
       when operation in [:fact_confirm, :legacy_fact_confirm],
       do: Facts.confirm(attrs, audit)

  defp execute(:fact_archive, attrs, audit, _transport), do: Facts.archive(attrs, audit)
  defp execute(:fact_retry_embedding, attrs, _audit, _transport), do: Facts.retry_embedding(attrs)

  defp label_target(operation)
       when operation in [:fact_label_list, :fact_label_bind, :fact_label_unbind],
       do: :fact

  defp label_target(operation)
       when operation in [:habit_label_list, :habit_label_bind, :habit_label_unbind],
       do: :habit

  defp label_target(operation)
       when operation in [:skill_label_list, :skill_label_bind, :skill_label_unbind],
       do: :skill

  defp label_selector(%{label_id: id, name: nil, value: nil}) when not is_nil(id),
    do: {:ok, {:id, id}}

  defp label_selector(%{label_id: nil, name: name, value: value})
       when not is_nil(name) and not is_nil(value),
       do: {:ok, {:pair, name, value}}

  defp label_selector(_attrs),
    do: Input.invalid(:fields, "supply either label_id or both name and value")

  defp list_knowledge(kind, %{view: view, q: nil} = attrs) when view != "effective",
    do: list_management(kind, attrs)

  defp list_knowledge(_kind, %{view: "management"}),
    do: Input.invalid(:q, "semantic search is available only in the effective view")

  defp list_knowledge(_kind, %{confirmed: false}),
    do: Input.invalid(:confirmed, "the effective view only includes confirmed content")

  defp list_knowledge(_kind, %{archived: true}),
    do: Input.invalid(:archived, "the effective view only includes unarchived content")

  defp list_knowledge(kind, attrs) do
    with {:ok, rows} <- list_effective(kind, attrs) do
      within_budget({:ok, %{records: rows}}, :mcp, :knowledge_result_too_large)
    end
  end

  defp list_management(:habit, attrs), do: {:ok, Habits.list(attrs)}
  defp list_management(:fact, attrs), do: Facts.list_for_mcp(attrs)

  defp list_effective(:habit, %{label_id: label_id, q: q}), do: Habits.list_effective(label_id, q)

  defp list_effective(:fact, %{label_id: label_id, q: q}),
    do: FactIndex.list_effective(label_id, q)

  defp within_budget(answer, transport, error) do
    with {:ok, result} <- answer do
      required = result |> encoded_result(transport) |> IO.iodata_length()
      available = min(config(:skill_server_bytes), config(:skill_client_bytes))

      if required <= available do
        {:ok, result}
      else
        {:error, error, %{required_bytes: required, available_bytes: available}}
      end
    end
  end

  defp encoded_result(result, :http), do: Phoenix.json_library().encode_to_iodata!(result)

  defp encoded_result(result, :mcp) do
    # The MCP library includes a JSON text fallback in addition to structuredContent.
    result |> Serializer.tool_result() |> JSON.encode_to_iodata!()
  end

  defp config(key),
    do: :rinto_pmo_web |> Application.fetch_env!(__MODULE__) |> Keyword.fetch!(key)
end
