defmodule RintoPMOWeb.KnowledgeAPI do
  @moduledoc false

  alias FastestMCP.Transport.Serializer
  alias RintoPMO.Knowledge.{Facts, Habits, Input, Labels}
  alias RintoPMOWeb.MCP.Schema

  @fact_text {:nonblank, 8_192}
  @evidence {:nonblank, 65_536}
  @request_id {:nonblank, 128}
  @label_name {:nonblank, 128}
  @label_value {:nonblank, 256}
  @fact [project_id: :id, id: :id]
  @revision @fact ++ [revision_id: :id]

  def fields(:habit_register) do
    [
      body: {:nonblank, config(:habit_body_bytes)},
      reference: optional({:text, config(:habit_reference_bytes)}),
      request_id: @request_id,
      source: optional({:nonblank, 2_048})
    ]
  end

  def fields(:habit_list) do
    [confirmed: optional(:boolean), archived: optional(:boolean), label_id: optional(:id)]
  end

  def fields(:habit_show), do: [id: :id]
  def fields(:habit_skill_read), do: []
  def fields(:habit_archive), do: [ids: :ids, skill_id: optional(:id)]
  def fields(:habit_confirm), do: [id: :id]
  def fields(:label_list), do: []
  def fields(operation) when operation in [:habit_label_list, :skill_label_list], do: [id: :id]

  def fields(operation) when operation in [:habit_label_bind, :skill_label_bind] do
    [
      id: :id,
      label_id: {:default, :id, nil},
      name: {:default, @label_name, nil},
      value: {:default, @label_value, nil}
    ]
  end

  def fields(operation) when operation in [:habit_label_unbind, :skill_label_unbind],
    do: [id: :id, label_id: :id]

  def fields(:label_cleanup), do: [execute: {:default, :boolean, false}]

  def fields(:skill_record) do
    [name: {:nonblank, 512}, artifact_ref: {:nonblank, 1_024}, habit_ids: :ids]
  end

  def fields(:skill_list), do: [label_id: optional(:id)]
  def fields(:skill_show), do: [id: :id]

  def fields(:fact_register) do
    [
      project_id: :id,
      subject: {:nonblank, 512},
      applies_to: optional({:text, 1_024}),
      statement: @fact_text,
      evidence: optional({:text, 65_536}),
      request_id: @request_id
    ]
  end

  def fields(:fact_list) do
    [
      project_id: :id,
      state: optional({:enum, ~w(pending confirmed)}),
      archived: optional(:boolean)
    ]
  end

  def fields(:fact_show), do: @fact

  def fields(:fact_search) do
    [project_id: :id, q: {:nonblank, 4_096}, limit: {:default, {:integer, 1..50}, 10}]
  end

  def fields(:fact_propose_correction) do
    @fact ++
      [base_revision_id: :id, statement: @fact_text, evidence: @evidence, request_id: @request_id]
  end

  def fields(:fact_confirm), do: @revision ++ [expected_current_revision_id: {:nullable, :id}]
  def fields(:fact_archive), do: [project_id: :id, ids: :ids]
  def fields(:fact_retry_embedding), do: @revision

  def call(operation, params, audit, transport) do
    with {:ok, input} <- parse(params, fields(operation, transport)) do
      operation |> execute(input, audit, transport) |> error_details()
    end
  end

  defp error_details({:error, {:fact_revision_conflict, current}}),
    do: {:error, :fact_revision_conflict, %{current_revision_id: current}}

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

  defp constrain_schema(schema, operation)
       when operation in [:habit_label_bind, :skill_label_bind] do
    Map.put(schema, "oneOf", [
      %{"required" => ["label_id"], "maxProperties" => 2},
      %{"required" => ["name", "value"], "maxProperties" => 3}
    ])
  end

  defp constrain_schema(schema, :label_cleanup),
    do: put_in(schema, ["properties", "execute", "default"], false)

  defp constrain_schema(schema, _operation), do: schema

  # Skill labels are MCP-only; the REST list keeps its original query contract.
  defp fields(:skill_list, :http), do: []
  defp fields(:fact_library_list, :http), do: [label_id: optional(:id)]
  defp fields(operation, _transport), do: fields(operation)

  defp parse(params, specs) do
    known = Map.new(specs, fn {key, _spec} -> {to_string(key), key} end)
    attrs = Map.new(params, fn {key, value} -> {Map.get(known, key, key), value} end)
    Input.parse(attrs, specs)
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
  defp description(:limit), do: "Maximum results. Defaults to 10."
  defp description(:applies_to), do: "Applicable version or condition."
  defp description(:state), do: "Filter facts by current confirmation or pending revision."
  defp description(key), do: key |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp execute(:habit_register, attrs, audit, _transport), do: Habits.register(attrs, audit)
  defp execute(:habit_list, attrs, _audit, _transport), do: {:ok, Habits.list(attrs)}
  defp execute(:habit_show, attrs, _audit, _transport), do: Habits.show(attrs.id)
  defp execute(:habit_skill_read, _attrs, _audit, transport), do: temporary_skill(transport)
  defp execute(:habit_archive, attrs, audit, _transport), do: Habits.archive(attrs, audit)
  defp execute(:habit_confirm, attrs, _audit, :http), do: Habits.confirm(attrs.id)
  defp execute(:label_list, _attrs, _audit, _transport), do: {:ok, Labels.list()}

  defp execute(operation, attrs, _audit, _transport)
       when operation in [:habit_label_list, :skill_label_list],
       do: Labels.list_for(label_target(operation), attrs.id)

  defp execute(operation, attrs, _audit, _transport)
       when operation in [:habit_label_bind, :skill_label_bind] do
    with {:ok, selector} <- label_selector(attrs),
         do: Labels.bind(label_target(operation), attrs.id, selector)
  end

  defp execute(operation, attrs, _audit, _transport)
       when operation in [:habit_label_unbind, :skill_label_unbind],
       do: Labels.unbind(label_target(operation), attrs.id, attrs.label_id)

  defp execute(:label_cleanup, attrs, _audit, :mcp), do: Labels.cleanup(attrs.execute)

  defp execute(:skill_record, attrs, audit, _transport), do: Habits.record_skill(attrs, audit)

  defp execute(:skill_list, attrs, _audit, _transport),
    do: {:ok, Habits.list_skills(Map.get(attrs, :label_id))}

  defp execute(:skill_show, attrs, _audit, _transport), do: Habits.show_skill(attrs.id)

  defp execute(:fact_register, attrs, audit, _transport), do: Facts.register(attrs, audit)
  defp execute(:fact_list, attrs, _audit, _transport), do: Facts.list(attrs)
  defp execute(:fact_library_list, attrs, _audit, :http), do: Facts.list_library(attrs.label_id)
  defp execute(:fact_show, attrs, _audit, _transport), do: Facts.show(attrs)
  defp execute(:fact_search, attrs, _audit, _transport), do: Facts.search(attrs)

  defp execute(:fact_propose_correction, attrs, audit, _transport),
    do: Facts.propose(attrs, audit)

  defp execute(:fact_confirm, attrs, _audit, :http), do: Facts.confirm(attrs)
  defp execute(:fact_archive, attrs, _audit, :http), do: Facts.archive(attrs)
  defp execute(:fact_retry_embedding, attrs, _audit, :http), do: Facts.retry_embedding(attrs)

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

  defp temporary_skill(transport) do
    result = Habits.temporary_skill()
    required = result |> encoded_skill(transport) |> IO.iodata_length()
    available = min(config(:skill_server_bytes), config(:skill_client_bytes))

    if required <= available do
      {:ok, result}
    else
      {:error, :skill_too_large, %{required_bytes: required, available_bytes: available}}
    end
  end

  defp encoded_skill(result, :http), do: Phoenix.json_library().encode_to_iodata!(result)

  defp encoded_skill(result, :mcp) do
    # The MCP library includes a JSON text fallback in addition to structuredContent.
    result |> Serializer.tool_result() |> JSON.encode_to_iodata!()
  end

  defp config(key),
    do: :rinto_pmo_web |> Application.fetch_env!(__MODULE__) |> Keyword.fetch!(key)
end
