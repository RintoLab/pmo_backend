defmodule RintoPMO.Knowledge.Cases.Input do
  @moduledoc false

  # Keep JSON keys as strings: the immutable snapshot must compare equal after
  # a jsonb round trip. Collect errors before sorting any client-supplied rows.
  @page %{"cursor" => {:optional, :cursor}, "limit" => {:optional, 1..50}}
  @case_id %{"case_id" => :id}
  @snapshot %{
    "subject" => 256,
    "background" => 2048,
    "conditions" => 2048,
    "decision" => 1024,
    "decided_at" => :time,
    "options" => {:rows, :option},
    "selected_key" => :key,
    "decision_kind" => ~w(human agent joint),
    "decider_ids" => {:ids, :actor, 8},
    "attribution_basis" => 1024,
    "label_ids" => {:ids, :id, 32},
    "reasons" => {:rows, :reason},
    "sources" => {:rows, :source}
  }
  @registration %{
    "request_id" => :request_id,
    "snapshot" => @snapshot,
    "participation_confirmed" => [true],
    "sharing_confirmed" => [true]
  }
  @commands %{
    register: @registration,
    revise:
      Map.merge(@registration, %{
        "case_id" => :id,
        "expected_revision_id" => :id,
        "change_note" => 1024
      }),
    list:
      Map.merge(@page, %{
        "label_ids" => {:ids, :id, 32},
        "label_match" => {:optional, ~w(all any)},
        "q" => {:optional, 128},
        "issue_id" => {:optional, :id},
        "workspace_id" => {:optional, :id}
      }),
    history: Map.merge(@page, @case_id),
    show: Map.put(@case_id, "revision_id", {:optional, :id}),
    forward: Map.merge(@page, %{"habit_id" => :id, "habit_revision_id" => :id}),
    reverse:
      Map.merge(@page, %{
        "case_id" => :id,
        "case_revision_id" => {:optional, :id},
        "all_versions" => {:optional, [true, false]}
      })
  }
  @citation %{
    "case_id" => :id,
    "case_revision_id" => :id,
    "impact_note" => 1024,
    "change_kind" => ~w(condition preference both unclear initial),
    "effect" => {:optional, [nil | ~w(support exception narrow expand overturn)]}
  }
  @safe 1..9_007_199_254_740_991

  def fields(op), do: Map.fetch!(@commands, op)
  def citation_fields, do: @citation

  def parse(op, params) do
    case field(params, fields(op), "") do
      {:ok, input} -> check(op, input)
      {:error, errors} -> {:error, {:validation_error, errors}}
    end
  end

  def citations(rows) when is_list(rows) and length(rows) <= 32 do
    case array(rows, @citation, "case_refs", "case_id") do
      {:ok, refs} -> {:ok, Enum.map(refs, &Map.put_new(&1, "effect", nil))}
      {:error, errors} -> {:error, {:validation_error, errors}}
    end
  end

  def citations(_), do: invalid("case_refs")

  def invalid(path, reason \\ "invalid"), do: {:error, {:validation_error, %{path => [reason]}}}

  defp check(:list, p) do
    if Map.has_key?(p, "issue_id") == Map.has_key?(p, "workspace_id"),
      do: {:ok, Map.put_new(p, "label_match", "all")},
      else: invalid("issue_id")
  end

  defp check(:reverse, p) do
    all = Map.get(p, "all_versions", false)

    if all != Map.has_key?(p, "case_revision_id"),
      do: {:ok, Map.put(p, "all_versions", all)},
      else: invalid("case_revision_id")
  end

  defp check(_, %{"snapshot" => s} = p) do
    if Enum.any?(s["options"], &(&1["key"] == s["selected_key"])),
      do: {:ok, p},
      else: invalid("snapshot.selected_key")
  end

  defp check(_, p), do: {:ok, p}

  defp field(value, shape, path) when is_map(shape) and not is_struct(shape) and is_map(value) do
    errors =
      if Map.keys(value) -- Map.keys(shape) == [], do: %{}, else: %{"fields" => ["invalid"]}

    Enum.reduce(shape, {%{}, errors}, fn {k, t}, {acc, errs} ->
      name = if path == "", do: k, else: path <> "." <> k

      case parse_member(Map.fetch(value, k), t, name) do
        :omit -> {acc, errs}
        {:ok, v} -> {Map.put(acc, k, v), errs}
        {:error, e} -> {acc, Map.merge(errs, e)}
      end
    end)
    |> result()
  end

  defp field(value, {:ids, type, max}, path) when is_list(value) and length(value) in 1..max//1 do
    with {:ok, ids} <- array(value, type, path, nil), do: {:ok, Enum.sort(Enum.uniq(ids))}
  end

  defp field(value, {:rows, kind}, path) when is_list(value) and length(value) in 1..12,
    do: array(value, kind, path, "key")

  defp field(v, :option, p) when is_map(v),
    do: field(v, %{"key" => :key, "summary" => 512, "tradeoff" => 1024}, p)

  defp field(%{"kind" => kind} = v, :reason, p) do
    extra =
      case kind do
        "stated" -> %{"actor_id" => :actor, "source_key" => :key, "text" => 1024}
        "inferred" -> %{"text" => 1024}
        _ -> %{}
      end

    field(v, Map.merge(extra, %{"key" => :key, "kind" => ~w(stated inferred unknown)}), p)
  end

  defp field(%{"kind" => kind} = v, :source, p) do
    base = %{
      "key" => :key,
      "summary" => 1024,
      "purpose" => ~w(conditions options decision),
      "kind" => ~w(issue discussion draft_book document external)
    }

    locator =
      if kind == "discussion",
        do: %{},
        else: Map.put(locator(kind, v), "anchor", {:optional, 128})

    field(v, Map.merge(base, locator), p)
  end

  defp field("human", :actor, _), do: {:ok, "human"}

  defp field(v, t, p) when t in [:actor, :id] and byte_size(v) == 36 do
    case Ecto.UUID.cast(v) do
      {:ok, id} -> {:ok, String.downcase(id)}
      _ -> error(p)
    end
  end

  defp field(v, :key, p) when is_binary(v),
    do: valid(v, Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, v), p)

  defp field(v, :cursor, p) when byte_size(v) in 1..512,
    do: valid(v, Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, v), p)

  defp field(v, :request_id, p) when byte_size(v) in 1..128, do: valid(v, text?(v), p)
  defp field(nil, :time, _), do: {:ok, nil}

  defp field(v, :time, p) when is_binary(v) do
    with true <-
           Regex.match?(
             ~r/\A\d{4}-\d\d-\d\d[Tt]\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|[+-]\d\d:\d\d)\z/,
             v
           ),
         {:ok, dt, _} <- DateTime.from_iso8601(v) do
      {:ok, DateTime.to_iso8601(DateTime.truncate(dt, :microsecond))}
    else
      _ -> error(p)
    end
  end

  defp field(v, max, p) when is_integer(max) and is_binary(v) do
    text = v |> String.replace(["\r\n", "\r"], "\n") |> String.trim()
    if byte_size(text) > max, do: error(p, "too_long"), else: valid(text, text?(text), p)
  end

  defp field(v, %Range{} = range, p) when is_integer(v), do: valid(v, v in range, p)
  defp field(v, enum, p) when is_list(enum), do: valid(v, v in enum, p)
  defp field(_, _, p), do: error(p)

  defp text?(v), do: String.valid?(v) and String.trim(v) != "" and not String.contains?(v, <<0>>)
  defp valid(v, true, _), do: {:ok, v}
  defp valid(_, false, p), do: error(p)
  defp error(p, code \\ "invalid"), do: {:error, %{p => [code]}}
  defp result({values, errors}) when map_size(errors) == 0, do: {:ok, values}
  defp result({_, errors}), do: {:error, errors}

  defp parse_member(:error, {:optional, _}, _), do: :omit
  defp parse_member(:error, _, p), do: error(p, "required")
  defp parse_member({:ok, v}, {:optional, t}, p), do: field(v, t, p)
  defp parse_member({:ok, v}, t, p), do: field(v, t, p)

  defp locator("issue", v) do
    version =
      if Map.has_key?(v, "comment_id") or Map.has_key?(v, "comment_revision"),
        do: %{"comment_id" => :id, "comment_revision" => @safe},
        else: %{"description_revision" => @safe}

    Map.merge(version, %{"workspace_id" => :id, "issue_id" => :id})
  end

  defp locator("draft_book", _),
    do: %{"draft_book_id" => :id, "document_id" => :id, "version" => 1..2_147_483_647}

  defp locator("document", _), do: %{"document_id" => :id, "revision_id" => :id}
  defp locator("external", _), do: %{"record_key" => 128, "record_version" => 128}
  defp locator(_, _), do: %{}

  defp array(items, type, path, key) do
    items
    |> Enum.with_index()
    |> Enum.reduce({[], %{}}, fn {item, i}, {acc, errs} ->
      p = "#{path}.#{i}"

      case field(item, type, p) do
        {:error, e} -> {acc, Map.merge(errs, e)}
        {:ok, v} -> append(acc, errs, v, key, p)
      end
    end)
    |> then(fn {xs, errors} -> result({Enum.reverse(xs), errors}) end)
  end

  defp append(acc, errs, v, key, p) do
    if key && Enum.any?(acc, &(&1[key] == v[key])),
      do: {acc, Map.put(errs, p <> "." <> key, ["duplicate"])},
      else: {[v | acc], errs}
  end
end
