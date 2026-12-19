defmodule RintoPMO.Cases.Input do
  @moduledoc """
  Pure input validation, byte-budget calculation, cursor encoding and LIKE
  escaping for the Cases domain. Performs no database I/O.
  """

  @max_title_bytes 240
  @max_editable_bytes 12_288
  @max_note_bytes 300
  @max_query_bytes 256
  @max_seq 9_007_199_254_740_991
  @max_list_items 12
  @max_label_ids 50
  @max_limit 50

  @editable_keys ~w(title conditions options decision rationale decided_by sources)
  @editable_atoms ~w(title conditions options decision rationale decided_by sources)a
  @source_kinds ~w(document fact habit draft issue comment code chat external)
  @uuid_source_kinds ~w(document fact habit)
  @decided_modes ~w(human agent joint)
  @person_kinds ~w(human agent)
  @relation_kinds ~w(supplements replaces)
  @link_target_kinds ~w(fact habit case)
  @impact_groups ~w(facts habits outbound_cases inbound_cases)

  @banned_versions MapSet.new([
                     "latest",
                     "head",
                     "main",
                     "master",
                     "trunk",
                     "default",
                     "current",
                     "最新",
                     "最新版",
                     "当前版本"
                   ])

  @positive_int_regex ~r/\A[1-9][0-9]*\z/
  @non_neg_int_regex ~r/\A(?:0|[1-9][0-9]*)\z/
  @commit_sha_regex ~r/\A(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})\z/
  @fingerprint_ts_regex ~r/\Asha256:[0-9a-fA-F]{64}@\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\z/
  @bare_url_regex ~r/\Ahttps?:\/\/\S+\z/i

  @type error_result ::
          {:error, :validation_error, %{String.t() => [String.t()]}}
          | {:error, :case_payload_too_large, %{required_bytes: pos_integer(), max_bytes: 12_288}}

  @spec max_editable_bytes() :: pos_integer()
  def max_editable_bytes, do: @max_editable_bytes

  @spec editable_keys() :: [String.t()]
  def editable_keys, do: @editable_keys

  @spec parse_uuid(term(), String.t()) :: {:ok, String.t()} | error_result()
  def parse_uuid(value, field \\ "id") do
    case cast_uuid(value) do
      {:ok, id} -> {:ok, id}
      :error -> invalid(field, "must be a valid UUID")
    end
  end

  @spec parse_expected_seq(term()) :: {:ok, pos_integer()} | error_result()
  def parse_expected_seq(value) do
    case cast_pos_int(value) do
      {:ok, seq} when seq <= @max_seq -> {:ok, seq}
      _ -> invalid("expected_seq", "must be a positive integer")
    end
  end

  @spec parse_relation_kind(term()) :: {:ok, String.t()} | error_result()
  def parse_relation_kind(kind) when kind in @relation_kinds, do: {:ok, kind}
  def parse_relation_kind(_), do: invalid("kind", "must be one of: supplements, replaces")

  @spec parse_target_kind(term()) :: {:ok, String.t()} | error_result()
  def parse_target_kind(kind) when kind in @link_target_kinds, do: {:ok, kind}

  def parse_target_kind(_),
    do: invalid("target_kind", "must be one of: fact, habit, case")

  @spec parse_impact_group(term()) :: {:ok, String.t()} | error_result()
  def parse_impact_group(group) when group in @impact_groups, do: {:ok, group}

  def parse_impact_group(_),
    do: invalid("group", "must be one of: facts, habits, outbound_cases, inbound_cases")

  @spec parse_register(map()) ::
          {:ok, %{editable: map(), request_id: String.t()}} | error_result()
  def parse_register(params) when is_map(params) do
    params = stringify_keys(params)
    allowed = MapSet.new(["request_id" | @editable_keys])

    with :ok <- check_allowed_keys(params, allowed),
         {:ok, request_id} <- parse_uuid(Map.get(params, "request_id"), "request_id"),
         {:ok, editable} <- validate_editable(params) do
      {:ok, %{editable: editable, request_id: request_id}}
    end
  end

  def parse_register(_), do: invalid("fields", "must be a JSON object")

  @spec parse_update(map()) ::
          {:ok, %{expected_seq: pos_integer(), patch: map(), correction_note: String.t()}}
          | error_result()
  def parse_update(params) when is_map(params) do
    params = stringify_keys(params)
    allowed = MapSet.new(~w(expected_seq patch correction_note))

    with :ok <- check_allowed_keys(params, allowed),
         {:ok, expected_seq} <- parse_expected_seq(Map.get(params, "expected_seq")),
         {:ok, note} <-
           parse_nonblank(Map.get(params, "correction_note"), "correction_note", @max_note_bytes),
         {:ok, patch} <- parse_patch(Map.get(params, "patch")) do
      {:ok, %{expected_seq: expected_seq, patch: patch, correction_note: note}}
    end
  end

  def parse_update(_), do: invalid("fields", "must be a JSON object")

  @spec validate_merged_editable(map(), map()) :: {:ok, map()} | error_result()
  def validate_merged_editable(current_editable, patch)
      when is_map(current_editable) and is_map(patch) do
    merged =
      Enum.reduce(@editable_keys, %{}, fn key, acc ->
        value =
          if Map.has_key?(patch, key) do
            Map.fetch!(patch, key)
          else
            Map.fetch!(current_editable, key)
          end

        Map.put(acc, key, value)
      end)

    validate_editable(merged)
  end

  @spec editable_from_case(struct()) :: map()
  def editable_from_case(case_row) do
    %{
      "title" => case_row.title,
      "conditions" => case_row.conditions,
      "options" => case_row.options,
      "decision" => case_row.decision,
      "rationale" => case_row.rationale,
      "decided_by" => case_row.decided_by,
      "sources" => case_row.sources
    }
  end

  @spec editable_payload_bytes(map()) :: non_neg_integer()
  def editable_payload_bytes(editable) do
    editable
    |> canonical_editable_payload()
    |> JSON.encode_to_iodata!()
    |> IO.iodata_length()
  end

  @spec canonical_editable_payload(map()) :: map()
  def canonical_editable_payload(e) do
    decided_by = e["decided_by"]
    basis = decided_by["basis"]

    %{
      "title" => e["title"],
      "conditions" => e["conditions"],
      "options" => e["options"],
      "decision" => e["decision"],
      "rationale" => e["rationale"],
      "decided_by" => %{
        "mode" => decided_by["mode"],
        "people" =>
          Enum.map(decided_by["people"], fn p ->
            %{
              "kind" => p["kind"],
              "label" => p["label"],
              "actor_id" => Map.get(p, "actor_id")
            }
          end),
        "basis" => %{
          "source_index" => basis["source_index"],
          "note" => basis["note"]
        }
      },
      "sources" =>
        Enum.map(e["sources"], fn s ->
          %{
            "kind" => s["kind"],
            "locator" => s["locator"],
            "version" => s["version"]
          }
        end)
    }
  end

  @spec parse_list_filters(map(), :list | :search, keyword()) :: {:ok, map()} | error_result()
  def parse_list_filters(params, mode, opts \\ [])
      when is_map(params) and mode in [:list, :search] do
    params = stringify_keys(params)
    default_limit = Keyword.get(opts, :default_limit, 20)
    http? = Keyword.get(opts, :http, false)

    allowed =
      case mode do
        :list -> MapSet.new(~w(pending_delete label_ids label_match cursor limit))
        :search -> MapSet.new(~w(q pending_delete label_ids label_match cursor limit))
      end

    with :ok <- check_list_keys(params, allowed, mode),
         {:ok, q} <- parse_search_query(params, mode),
         {:ok, pending_delete} <-
           parse_optional_bool(Map.get(params, "pending_delete"), "pending_delete", http?),
         {:ok, label_ids} <- parse_optional_label_ids(Map.get(params, "label_ids"), http?),
         {:ok, label_match} <- parse_label_match(Map.get(params, "label_match"), label_ids),
         {:ok, limit} <- parse_optional_limit(Map.get(params, "limit"), default_limit, http?),
         {:ok, cursor} <- parse_optional_cursor_string(Map.get(params, "cursor")) do
      {:ok,
       %{
         q: q,
         pending_delete: pending_delete,
         label_ids: label_ids,
         label_match: label_match,
         limit: limit,
         cursor: cursor
       }}
    end
  end

  @spec parse_pagination(map(), keyword()) ::
          {:ok, %{cursor: String.t() | nil, limit: pos_integer()}} | error_result()
  def parse_pagination(params, opts \\ []) when is_map(params) do
    params = stringify_keys(params)
    default_limit = Keyword.get(opts, :default_limit, 20)
    http? = Keyword.get(opts, :http, false)
    extra_allowed = Keyword.get(opts, :extra_allowed, [])
    allowed = MapSet.new(["cursor", "limit" | extra_allowed])

    with :ok <- check_allowed_keys(params, allowed),
         {:ok, limit} <- parse_optional_limit(Map.get(params, "limit"), default_limit, http?),
         {:ok, cursor} <- parse_optional_cursor_string(Map.get(params, "cursor")) do
      {:ok, %{cursor: cursor, limit: limit}}
    end
  end

  @spec encode_cursor(term(), map()) :: String.t()
  def encode_cursor(query_fingerprint, sort_keys) when is_map(sort_keys) do
    sort_keys
    |> Map.put("q", query_hash(query_fingerprint))
    |> JSON.encode_to_iodata!()
    |> IO.iodata_to_binary()
    |> Base.url_encode64(padding: false)
  end

  @spec decode_cursor(String.t() | nil, term(), [String.t()]) ::
          {:ok, map() | nil} | error_result()
  def decode_cursor(nil, _query_fingerprint, _expected_keys), do: {:ok, nil}

  def decode_cursor(token, query_fingerprint, expected_keys) when is_binary(token) do
    expected_hash = query_hash(query_fingerprint)
    expected_set = MapSet.new(["q" | expected_keys])

    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         {:ok, decoded} when is_map(decoded) <- JSON.decode(raw),
         true <- MapSet.new(Map.keys(decoded)) == expected_set,
         ^expected_hash <- Map.get(decoded, "q") do
      {:ok, Map.delete(decoded, "q")}
    else
      _ -> invalid("cursor", "is invalid or does not match this query")
    end
  end

  def decode_cursor(_, _, _), do: invalid("cursor", "is invalid or does not match this query")

  @spec escape_like(String.t()) :: String.t()
  def escape_like(text) when is_binary(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  @spec invalid(String.t(), String.t()) ::
          {:error, :validation_error, %{String.t() => [String.t()]}}
  def invalid(field, message), do: {:error, :validation_error, %{field => [message]}}

  # -- Editable field validation --

  defp parse_patch(patch) when is_map(patch) do
    patch = stringify_keys(patch)
    allowed = MapSet.new(@editable_keys)

    with :ok <- check_allowed_keys(patch, allowed) do
      null_key =
        Enum.find(@editable_keys, fn k -> Map.has_key?(patch, k) and is_nil(patch[k]) end)

      if null_key do
        invalid(null_key, "cannot be null")
      else
        {:ok, patch}
      end
    end
  end

  defp parse_patch(_), do: invalid("patch", "must be a JSON object")

  defp validate_editable(params) do
    {errors, result} = {%{}, %{}}

    {errors, result} =
      collect_field(
        errors,
        result,
        "title",
        parse_nonblank(params["title"], "title", @max_title_bytes)
      )

    {errors, result} =
      collect_field(
        errors,
        result,
        "conditions",
        parse_nonblank(params["conditions"], "conditions", :infinity)
      )

    {errors, result} = collect_field(errors, result, "options", parse_options(params["options"]))

    {errors, result} =
      collect_field(
        errors,
        result,
        "decision",
        parse_nonblank(params["decision"], "decision", :infinity)
      )

    {errors, result} =
      collect_field(
        errors,
        result,
        "rationale",
        parse_nonblank(params["rationale"], "rationale", :infinity)
      )

    {errors, result} = collect_field(errors, result, "sources", parse_sources(params["sources"]))

    source_count = if is_list(result["sources"]), do: length(result["sources"]), else: 0

    {errors, result} =
      collect_field(
        errors,
        result,
        "decided_by",
        parse_decided_by(params["decided_by"], source_count)
      )

    if map_size(errors) > 0 do
      {:error, :validation_error, errors}
    else
      size = editable_payload_bytes(result)

      if size <= @max_editable_bytes do
        {:ok, canonical_editable_payload(result)}
      else
        {:error, :case_payload_too_large, %{required_bytes: size, max_bytes: @max_editable_bytes}}
      end
    end
  end

  defp collect_field(errors, result, key, {:ok, value}),
    do: {errors, Map.put(result, key, value)}

  defp collect_field(errors, result, _key, {:error, :validation_error, field_errors}),
    do: {merge_errors(errors, field_errors), result}

  defp parse_options(options) when is_list(options) do
    count = length(options)

    if count < 1 or count > @max_list_items do
      invalid("options", "must contain between 1 and #{@max_list_items} items")
    else
      options
      |> Enum.with_index()
      |> Enum.reduce({%{}, []}, fn {item, idx}, {errs, acc} ->
        case parse_nonblank(item, "options.#{idx}", :infinity) do
          {:ok, trimmed} -> {errs, [trimmed | acc]}
          {:error, :validation_error, fe} -> {merge_errors(errs, fe), acc}
        end
      end)
      |> finalize_list()
    end
  end

  defp parse_options(_),
    do: invalid("options", "must be a list of 1 to #{@max_list_items} strings")

  defp parse_sources(sources) when is_list(sources) do
    count = length(sources)

    if count < 1 or count > @max_list_items do
      invalid("sources", "must contain between 1 and #{@max_list_items} items")
    else
      sources
      |> Enum.with_index()
      |> Enum.reduce({%{}, []}, fn {item, idx}, {errs, acc} ->
        case parse_source(item, idx) do
          {:ok, source} -> {errs, [source | acc]}
          {:error, :validation_error, fe} -> {merge_errors(errs, fe), acc}
        end
      end)
      |> finalize_list()
    end
  end

  defp parse_sources(_), do: invalid("sources", "must be a list of 1 to #{@max_list_items} items")

  defp parse_source(source, idx) when is_map(source) do
    source = stringify_keys(source)
    prefix = "sources.#{idx}"
    allowed = MapSet.new(~w(kind locator version))

    case check_allowed_keys(source, allowed, prefix) do
      {:error, :validation_error, fe} ->
        {:error, :validation_error, fe}

      :ok ->
        errs = %{}

        {errs, kind} =
          case source["kind"] do
            k when k in @source_kinds -> {errs, k}
            _ -> {add_error(errs, "#{prefix}.kind", "must be a valid source kind"), nil}
          end

        {errs, locator} =
          case parse_source_locator(kind, source["locator"], "#{prefix}.locator") do
            {:ok, v} -> {errs, v}
            {:error, :validation_error, fe} -> {merge_errors(errs, fe), nil}
          end

        {errs, version} =
          case parse_source_version(kind, source["version"], "#{prefix}.version") do
            {:ok, v} -> {errs, v}
            {:error, :validation_error, fe} -> {merge_errors(errs, fe), nil}
          end

        if map_size(errs) > 0 do
          {:error, :validation_error, errs}
        else
          {:ok, %{"kind" => kind, "locator" => locator, "version" => version}}
        end
    end
  end

  defp parse_source(_other, idx), do: invalid("sources.#{idx}", "must be an object")

  defp parse_source_locator(kind, value, field) when kind in @uuid_source_kinds do
    case parse_nonblank(value, field, :infinity) do
      {:ok, trimmed} ->
        case cast_uuid(trimmed) do
          {:ok, uuid} -> {:ok, uuid}
          :error -> invalid(field, "must be a valid UUID for #{kind} source")
        end

      error ->
        error
    end
  end

  defp parse_source_locator(_kind, value, field), do: parse_nonblank(value, field, :infinity)

  defp parse_source_version(kind, value, field) do
    with {:ok, trimmed} <- parse_nonblank(value, field, :infinity),
         :ok <- reject_vague_version(trimmed, field) do
      validate_kind_version(kind, trimmed, field)
    end
  end

  defp reject_vague_version(trimmed, field) do
    lower = String.downcase(trimmed)

    cond do
      MapSet.member?(@banned_versions, lower) ->
        invalid(field, "cannot be a mutable placeholder such as latest or branch name")

      Regex.match?(@bare_url_regex, trimmed) ->
        invalid(field, "cannot be a bare mutable URL")

      true ->
        :ok
    end
  end

  defp validate_kind_version(kind, trimmed, field) when kind in @uuid_source_kinds do
    case cast_uuid(trimmed) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> invalid(field, "must be a valid revision UUID for #{kind} source")
    end
  end

  defp validate_kind_version("draft", trimmed, field) do
    if Regex.match?(@positive_int_regex, trimmed) do
      {:ok, trimmed}
    else
      invalid(field, "must be a positive integer version for draft source")
    end
  end

  defp validate_kind_version(kind, trimmed, field) when kind in ["issue", "comment"] do
    if Regex.match?(@non_neg_int_regex, trimmed) or Regex.match?(@fingerprint_ts_regex, trimmed) do
      {:ok, trimmed}
    else
      invalid(field, "must be a non-negative revision number or sha256:<hex>@<UTC> fingerprint")
    end
  end

  defp validate_kind_version("code", trimmed, field) do
    if Regex.match?(@commit_sha_regex, trimmed) do
      {:ok, String.downcase(trimmed)}
    else
      invalid(field, "must be a full 40- or 64-character hexadecimal commit SHA")
    end
  end

  defp validate_kind_version(_kind, trimmed, _field), do: {:ok, trimmed}

  defp parse_decided_by(decided_by, source_count) when is_map(decided_by) do
    decided_by = stringify_keys(decided_by)
    allowed = MapSet.new(~w(mode people basis))

    case check_allowed_keys(decided_by, allowed, "decided_by") do
      {:error, :validation_error, fe} ->
        {:error, :validation_error, fe}

      :ok ->
        errs = %{}

        {errs, mode} =
          case decided_by["mode"] do
            m when m in @decided_modes -> {errs, m}
            _ -> {add_error(errs, "decided_by.mode", "must be one of: human, agent, joint"), nil}
          end

        {errs, people} =
          case parse_people(decided_by["people"], mode) do
            {:ok, list} -> {errs, list}
            {:error, :validation_error, fe} -> {merge_errors(errs, fe), nil}
          end

        {errs, basis} =
          case parse_basis(decided_by["basis"], source_count) do
            {:ok, b} -> {errs, b}
            {:error, :validation_error, fe} -> {merge_errors(errs, fe), nil}
          end

        if map_size(errs) > 0 do
          {:error, :validation_error, errs}
        else
          {:ok, %{"mode" => mode, "people" => people, "basis" => basis}}
        end
    end
  end

  defp parse_decided_by(_, _), do: invalid("decided_by", "must be an object")

  defp parse_people(people, mode) when is_list(people) and people != [] do
    {errs, acc, _seen} =
      people
      |> Enum.with_index()
      |> Enum.reduce({%{}, [], MapSet.new()}, fn {person, idx}, {errs, acc, seen} ->
        case parse_person(person, idx) do
          {:ok, parsed} ->
            dedup_key = {parsed["kind"], String.downcase(parsed["label"]), parsed["actor_id"]}

            if MapSet.member?(seen, dedup_key) do
              {add_error(errs, "decided_by.people.#{idx}", "is a duplicate decision maker"), acc,
               seen}
            else
              {errs, [parsed | acc], MapSet.put(seen, dedup_key)}
            end

          {:error, :validation_error, fe} ->
            {merge_errors(errs, fe), acc, seen}
        end
      end)

    list = Enum.reverse(acc)
    errs = validate_people_mode(errs, list, mode)

    if map_size(errs) > 0, do: {:error, :validation_error, errs}, else: {:ok, list}
  end

  defp parse_people(_, _), do: invalid("decided_by.people", "must be a non-empty list")

  defp parse_person(person, idx) when is_map(person) do
    person = stringify_keys(person)
    prefix = "decided_by.people.#{idx}"
    allowed = MapSet.new(~w(kind label actor_id))

    case check_allowed_keys(person, allowed, prefix) do
      {:error, :validation_error, fe} ->
        {:error, :validation_error, fe}

      :ok ->
        errs = %{}

        {errs, kind} =
          case person["kind"] do
            k when k in @person_kinds -> {errs, k}
            _ -> {add_error(errs, "#{prefix}.kind", "must be human or agent"), nil}
          end

        {errs, label} =
          case parse_nonblank(person["label"], "#{prefix}.label", :infinity) do
            {:ok, v} -> {errs, v}
            {:error, :validation_error, fe} -> {merge_errors(errs, fe), nil}
          end

        {errs, actor_id} =
          case Map.get(person, "actor_id") do
            nil ->
              {errs, nil}

            id ->
              case cast_uuid(id) do
                {:ok, uuid} ->
                  {errs, uuid}

                :error ->
                  {add_error(errs, "#{prefix}.actor_id", "must be a valid UUID or null"), nil}
              end
          end

        if map_size(errs) > 0 do
          {:error, :validation_error, errs}
        else
          {:ok, %{"kind" => kind, "label" => label, "actor_id" => actor_id}}
        end
    end
  end

  defp parse_person(_, idx), do: invalid("decided_by.people.#{idx}", "must be an object")

  defp validate_people_mode(errs, [], _mode), do: errs
  defp validate_people_mode(errs, _list, nil), do: errs

  defp validate_people_mode(errs, list, "human") do
    if Enum.all?(list, &(&1["kind"] == "human")) do
      errs
    else
      add_error(errs, "decided_by.people", "human mode only allows human decision makers")
    end
  end

  defp validate_people_mode(errs, list, "agent") do
    if Enum.all?(list, &(&1["kind"] == "agent")) do
      errs
    else
      add_error(errs, "decided_by.people", "agent mode only allows agent decision makers")
    end
  end

  defp validate_people_mode(errs, list, "joint") do
    has_human = Enum.any?(list, &(&1["kind"] == "human"))
    has_agent = Enum.any?(list, &(&1["kind"] == "agent"))

    if has_human and has_agent do
      errs
    else
      add_error(errs, "decided_by.people", "joint mode requires at least one human and one agent")
    end
  end

  defp parse_basis(basis, source_count) when is_map(basis) do
    basis = stringify_keys(basis)
    allowed = MapSet.new(~w(source_index note))

    case check_allowed_keys(basis, allowed, "decided_by.basis") do
      {:error, :validation_error, fe} ->
        {:error, :validation_error, fe}

      :ok ->
        errs = %{}

        {errs, source_index} =
          case basis["source_index"] do
            n when is_integer(n) and n >= 1 and (source_count == 0 or n <= source_count) ->
              {errs, n}

            _ ->
              msg =
                if source_count > 0,
                  do: "must be an integer between 1 and #{source_count}",
                  else: "must be a positive integer referencing a source"

              {add_error(errs, "decided_by.basis.source_index", msg), nil}
          end

        {errs, note} =
          case parse_nonblank(basis["note"], "decided_by.basis.note", :infinity) do
            {:ok, v} -> {errs, v}
            {:error, :validation_error, fe} -> {merge_errors(errs, fe), nil}
          end

        if map_size(errs) > 0 do
          {:error, :validation_error, errs}
        else
          {:ok, %{"source_index" => source_index, "note" => note}}
        end
    end
  end

  defp parse_basis(_, _), do: invalid("decided_by.basis", "must be an object")

  # -- Query & pagination helpers --

  defp check_list_keys(params, allowed, :list) do
    if Map.has_key?(params, "q") do
      invalid("q", "is not allowed on list; use search")
    else
      check_allowed_keys(params, allowed)
    end
  end

  defp check_list_keys(params, allowed, :search), do: check_allowed_keys(params, allowed)

  defp parse_search_query(_params, :list), do: {:ok, nil}

  defp parse_search_query(params, :search),
    do: parse_nonblank(Map.get(params, "q"), "q", @max_query_bytes)

  defp parse_optional_bool(nil, _field, _http?), do: {:ok, nil}
  defp parse_optional_bool(val, _field, _http?) when is_boolean(val), do: {:ok, val}
  defp parse_optional_bool("true", _field, true), do: {:ok, true}
  defp parse_optional_bool("false", _field, true), do: {:ok, false}
  defp parse_optional_bool(_, field, _http?), do: invalid(field, "must be a boolean")

  defp parse_optional_label_ids(nil, _http?), do: {:ok, nil}

  defp parse_optional_label_ids(value, true) when is_binary(value) do
    if value == "" or byte_size(value) > @max_label_ids * 37 do
      invalid("label_ids", "must contain 1 to #{@max_label_ids} valid UUIDs")
    else
      parse_label_id_list(String.split(value, ","))
    end
  end

  defp parse_optional_label_ids(ids, _http?) when is_list(ids), do: parse_label_id_list(ids)

  defp parse_optional_label_ids(_, _http?),
    do: invalid("label_ids", "must contain 1 to #{@max_label_ids} valid UUIDs")

  defp parse_label_id_list(ids) do
    count = length(ids)

    if count < 1 or count > @max_label_ids do
      invalid("label_ids", "must contain 1 to #{@max_label_ids} valid UUIDs")
    else
      Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
        case cast_uuid(id) do
          {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
          :error -> {:halt, invalid("label_ids", "must contain valid UUIDs")}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, list |> Enum.uniq() |> Enum.sort()}
        error -> error
      end
    end
  end

  defp parse_label_match(nil, nil), do: {:ok, nil}
  defp parse_label_match(_val, nil), do: invalid("label_match", "requires label_ids")
  defp parse_label_match(nil, _ids), do: {:ok, "all"}
  defp parse_label_match(val, _ids) when val in ["all", "any"], do: {:ok, val}
  defp parse_label_match(_, _ids), do: invalid("label_match", "must be all or any")

  defp parse_optional_limit(nil, default, _http?), do: {:ok, default}

  defp parse_optional_limit(val, _default, _http?) when is_integer(val) and val in 1..@max_limit,
    do: {:ok, val}

  defp parse_optional_limit(val, _default, true) when is_binary(val) do
    case cast_pos_int(val) do
      {:ok, n} when n in 1..@max_limit -> {:ok, n}
      _ -> invalid("limit", "must be an integer between 1 and #{@max_limit}")
    end
  end

  defp parse_optional_limit(_, _, _),
    do: invalid("limit", "must be an integer between 1 and #{@max_limit}")

  defp parse_optional_cursor_string(nil), do: {:ok, nil}

  defp parse_optional_cursor_string(value) when is_binary(value) and value != "" do
    if String.valid?(value) and not String.contains?(value, <<0>>),
      do: {:ok, value},
      else: invalid("cursor", "is invalid")
  end

  defp parse_optional_cursor_string(_), do: invalid("cursor", "must be a non-empty string")

  # -- Low-level utilities --

  defp parse_nonblank(value, field, max_bytes) when is_binary(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>) do
      trimmed = String.trim(value)

      cond do
        trimmed == "" ->
          invalid(field, "cannot be blank")

        max_bytes != :infinity and byte_size(trimmed) > max_bytes ->
          invalid(field, "must be at most #{max_bytes} UTF-8 bytes")

        true ->
          {:ok, trimmed}
      end
    else
      invalid(field, "must be valid UTF-8 text without null bytes")
    end
  end

  defp parse_nonblank(_, field, _max_bytes),
    do: invalid(field, "is required and must be a string")

  defp cast_uuid(id) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, String.downcase(uuid)}
      :error -> :error
    end
  end

  defp cast_uuid(_), do: :error

  defp cast_pos_int(n) when is_integer(n) and n >= 1, do: {:ok, n}

  defp cast_pos_int(s) when is_binary(s) do
    if Regex.match?(@positive_int_regex, s) do
      {:ok, String.to_integer(s)}
    else
      :error
    end
  end

  defp cast_pos_int(_), do: :error

  defp check_allowed_keys(params, allowed, field \\ "fields") do
    unknown = Enum.reject(Map.keys(params), &MapSet.member?(allowed, &1))

    if unknown == [] do
      :ok
    else
      invalid(field, "contains unexpected field(s): #{Enum.join(Enum.sort(unknown), ", ")}")
    end
  end

  defp stringify_keys(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp finalize_list({errs, _acc}) when map_size(errs) > 0, do: {:error, :validation_error, errs}
  defp finalize_list({_errs, acc}), do: {:ok, Enum.reverse(acc)}

  defp add_error(errs, key, msg), do: Map.update(errs, key, [msg], &(&1 ++ [msg]))

  defp merge_errors(left, right) do
    Map.merge(left, right, fn _k, a, b -> a ++ b end)
  end

  defp query_hash(term) do
    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  @spec editable_atoms() :: [atom()]
  def editable_atoms, do: @editable_atoms
end
