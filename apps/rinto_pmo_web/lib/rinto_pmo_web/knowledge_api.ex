defmodule RintoPMOWeb.KnowledgeAPI do
  @moduledoc false

  alias FastestMCP.OperationPipeline.Capabilities, as: WireCapabilities
  alias FastestMCP.Resources.Content
  alias FastestMCP.Transport.Serializer
  alias RintoPMO.Knowledge.{Facts, HabitManagement, Habits, Input, Labels, Skills}
  alias RintoPMO.Knowledge.ResourceExploration
  alias RintoPMO.Properties.Text
  alias RintoPMOWeb.MCP.Schema

  @fact_text {:nonblank, 8_192}
  @request_id {:nonblank, 128}
  @label_text {:text, 4096}
  @revision [id: :id, revision_id: :id]
  @sequence {:integer, 1..9_007_199_254_740_991}

  def fields(:habit_confirm), do: [id: :id, expected_content_seq: @sequence]

  def fields(:label_list), do: [k: optional(@label_text), v: optional(@label_text)]
  def fields(:fact_label_unbind), do: [id: :id, label_id: :id]

  def fields(:skill_confirm), do: [id: :id, expected_content_seq: @sequence]

  def fields(:fact_register) do
    [
      subject: {:nonblank, 512},
      applies_to: optional({:text, 1_024}),
      statement: @fact_text,
      evidence: optional({:text, 65_536}),
      request_id: @request_id
    ]
  end

  def fields(operation) when operation in [:fact_confirm, :habit_confirm_revision],
    do: @revision ++ [expected_current_revision_id: {:nullable, :id}]

  def fields(operation)
      when operation in [:fact_approval, :fact_reject, :habit_approval, :habit_reject_revision],
      do: @revision

  def fields(operation) when operation in [:fact_explore_resource, :habit_explore_resource],
    do: ResourceExploration.fields()

  def fields(:fact_request_exploration),
    do: @revision ++ [request_id: @request_id, question: @fact_text]

  def call(operation, params, audit, transport) do
    with {:ok, input} <- parse(params, fields(operation)) do
      operation |> execute(input, audit, transport) |> error_details()
    end
  end

  defp error_details({:error, {code, details}})
       when code in [:fact_revision_conflict, :habit_revision_conflict],
       do: {:error, code, details}

  defp error_details({:error, {:knowledge_content_conflict, current}}),
    do: {:error, :knowledge_content_conflict, %{current_content_seq: current}}

  defp error_details(result), do: result

  def schema(operation) do
    specs = fields(operation)
    properties = Map.new(specs, fn {key, spec} -> {to_string(key), shape(spec, key)} end)

    required =
      for {key, spec} <- specs, not match?({:default, _, _}, spec), do: to_string(key)

    Schema.object(properties, required)
  end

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

  defp shape(:boolean, key), do: Schema.boolean(description(key), nil)

  defp description(:id), do: "The record ID."
  defp description(:label_id), do: "Stable label UUID."
  defp description(:request_id), do: "Client-generated idempotency key."

  defp description(:applies_to), do: "Applicable version or condition."
  defp description(key), do: key |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp execute(:habit_confirm, attrs, audit, _transport),
    do: HabitManagement.confirm(attrs, audit)

  defp execute(:habit_approval, attrs, _audit, :http), do: HabitManagement.approval(attrs)
  defp execute(:habit_confirm_revision, attrs, audit, :http), do: Habits.confirm(attrs, audit)
  defp execute(:habit_reject_revision, attrs, audit, :http), do: Habits.reject(attrs, audit)

  defp execute(:fact_explore_resource, attrs, _audit, :http),
    do: ResourceExploration.request(:fact, attrs)

  defp execute(:habit_explore_resource, attrs, _audit, :http),
    do: ResourceExploration.request(:habit, attrs)

  defp execute(:label_list, %{k: nil, v: v}, _audit, _transport) when not is_nil(v),
    do: Input.invalid(:k, "is required with v")

  defp execute(:label_list, attrs, _audit, _transport) do
    with {:ok, k, v} <- Text.filters(attrs.k, attrs.v) do
      {:ok, Labels.list(k, v)}
    end
  end

  defp execute(:skill_confirm, attrs, audit, _transport), do: Skills.confirm(attrs, audit)

  defp execute(:fact_confirm, attrs, audit, _transport), do: Facts.confirm(attrs, audit)

  defp execute(:fact_approval, attrs, _audit, :http), do: Facts.approval(attrs)
  defp execute(:fact_reject, attrs, audit, :http), do: Facts.reject(attrs, audit)

  defp execute(:fact_request_exploration, attrs, audit, :http),
    do: Facts.request_exploration(attrs, audit)

  @compact_budget 65_536

  @doc false
  def budget_limit, do: min(config(:skill_server_bytes), config(:skill_client_bytes))

  @doc false
  def compact_json_bytes(result), do: result |> JSON.encode_to_iodata!() |> IO.iodata_length()

  @doc false
  def tool_result_bytes(result, serializer_opts \\ []) do
    result
    |> Serializer.tool_result(nil, Keyword.take(serializer_opts, [:protocol_version]))
    |> apply_modern_wire_envelope(:tool, serializer_opts)
    |> JSON.encode_to_iodata!()
    |> IO.iodata_length()
  end

  @doc false
  def resource_result_bytes(result, canonical_uri, serializer_opts \\ []) do
    content = Content.new(result, uri: canonical_uri, mime_type: "application/json")

    canonical_uri
    |> Serializer.resource_result(
      "application/json",
      content,
      Keyword.take(serializer_opts, [:protocol_version])
    )
    |> apply_modern_wire_envelope(:resource, serializer_opts)
    |> JSON.encode_to_iodata!()
    |> IO.iodata_length()
  end

  @doc false
  def fits_tool_budget?(result, serializer_opts \\ []) do
    compact_json_bytes(result) <= @compact_budget and
      tool_result_bytes(result, serializer_opts) <= budget_limit()
  end

  @doc false
  def fits_resource_budget?(result, canonical_uri, serializer_opts \\ []) do
    fits_tool_budget?(result, serializer_opts) and
      resource_result_bytes(result, canonical_uri, serializer_opts) <= budget_limit()
  end

  @doc false
  def within_budget(answer, error, serializer_opts \\ []) do
    with {:ok, result} <- answer do
      required = result |> encoded_result(serializer_opts) |> IO.iodata_length()
      available = budget_limit()

      if required <= available do
        {:ok, result}
      else
        {:error, error, %{required_bytes: required, available_bytes: available}}
      end
    end
  end

  @doc false
  def within_resource_budget(answer, error, canonical_uri, serializer_opts \\ []) do
    with {:ok, result} <- answer do
      available = budget_limit()
      compact = compact_json_bytes(result)
      tool_bytes = tool_result_bytes(result, serializer_opts)
      resource_bytes = resource_result_bytes(result, canonical_uri, serializer_opts)
      required = max(compact, max(tool_bytes, resource_bytes))

      if compact <= @compact_budget and tool_bytes <= available and resource_bytes <= available do
        {:ok, result}
      else
        {:error, error,
         %{required_bytes: required, available_bytes: min(@compact_budget, available)}}
      end
    end
  end

  defp encoded_result(result, serializer_opts) do
    # The MCP library includes a JSON text fallback in addition to structuredContent.
    result |> Serializer.tool_result(nil, serializer_opts) |> JSON.encode_to_iodata!()
  end

  defp apply_modern_wire_envelope(wire, kind, opts) do
    if Keyword.get(opts, :protocol_version) == "2026-07-28" do
      wire = Map.put_new(wire, "resultType", "complete")

      wire =
        case Keyword.get(opts, :server) do
          %{metadata: _} = server ->
            meta =
              wire
              |> Map.get("_meta", %{})
              |> Map.put(
                "io.modelcontextprotocol/serverInfo",
                WireCapabilities.server_info(server)
              )

            Map.put(wire, "_meta", meta)

          _ ->
            wire
        end

      if kind == :resource do
        wire
        |> Map.put_new("ttlMs", 0)
        |> Map.put_new("cacheScope", "private")
      else
        wire
      end
    else
      wire
    end
  end

  defp config(key),
    do: :rinto_pmo_web |> Application.fetch_env!(__MODULE__) |> Keyword.fetch!(key)
end
