defmodule RintoPMOWeb.MCP.CaseContextBudget do
  @moduledoc """
  Dual-layer 65,536-byte budget fitting for MCP Case context attachment on
  knowledge detail reads (Tool and Resource) and standalone paginated Case tools.

  Auxiliary fetch or measurement failures are isolated so an already-readable
  base Fact or Habit never fails because of Case context attachment.
  """

  alias RintoPMO.Cases.Reads
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Capabilities, ResourceAddress}

  @auto_limit 5

  @doc """
  Conditionally attaches first-screen `case_context` (at most 5 summaries) to a
  successful `fact-show` / `habit-show` MCP tool result when `tool:case-context`
  is published, visible, and granted.
  """
  @spec attach_to_tool(:fact | :habit, String.t(), boolean(), map(), FastestMCP.Context.t()) ::
          map()
  def attach_to_tool(type, id, include_revisions?, base, ctx) do
    if Capabilities.tool_available?(ctx, "case-context") do
      serializer_opts = [
        protocol_version: ctx.negotiated_protocol_version,
        server: ctx.server
      ]

      fit_context(
        base,
        fn ->
          Reads.list_for_knowledge_entries(
            type,
            id,
            %{"limit" => @auto_limit},
            surface: :mcp,
            include_revisions: include_revisions?,
            skip_visibility_check: true
          )
        end,
        &KnowledgeAPI.fits_tool_budget?(&1, serializer_opts)
      )
    else
      base
    end
  end

  @doc """
  Conditionally attaches first-screen `case_context` to a successful
  `rinto://fact/{id}` or `rinto://habit/{id}` MCP resource read, measuring both
  the tool-result budget and the exact `Serializer.resource_result/4` wire size
  including canonical URI and query selectors.
  """
  @spec attach_to_resource(
          :fact | :habit,
          String.t(),
          map(),
          map(),
          FastestMCP.Context.t()
        ) :: map()
  def attach_to_resource(type, id, selectors, base, ctx) do
    if Capabilities.tool_available?(ctx, "case-context") do
      include_revisions? = Map.get(selectors, :include_revisions, false)
      canonical_uri = ResourceAddress.uri(Atom.to_string(type), id, selectors)

      serializer_opts = [
        protocol_version: ctx.negotiated_protocol_version,
        server: ctx.server
      ]

      fit_context(
        base,
        fn ->
          Reads.list_for_knowledge_entries(
            type,
            id,
            %{"limit" => @auto_limit},
            surface: :mcp,
            include_revisions: include_revisions?,
            skip_visibility_check: true
          )
        end,
        &KnowledgeAPI.fits_resource_budget?(&1, canonical_uri, serializer_opts)
      )
    else
      base
    end
  end

  @doc """
  Pure 4-tier degradation engine for attaching `case_context` to a base
  knowledge map without ever letting auxiliary failures break the base response.
  """
  @spec fit_context(map(), (-> {:ok, map()} | {:error, term()}), (map() -> boolean())) :: map()
  def fit_context(base, fetch_fn, fit_fn) do
    case safe_fetch(fetch_fn) do
      {:ok, %{entries: []} = page} ->
        candidate = Map.put(base, :case_context, Reads.format_page(page))

        if safe_fits?(candidate, fit_fn) do
          candidate
        else
          try_status_or_omit(base, "deferred", fit_fn)
        end

      {:ok, %{entries: entries} = page} ->
        shrink_or_defer(base, entries, page, fit_fn)

      :error ->
        try_status_or_omit(base, "unavailable", fit_fn)
    end
  end

  @doc """
  Fits a standalone paginated MCP tool result (`case-list`, `case-search`,
  `case-context`, `case-links`, `case-show section=edits|labels`) into the
  dual-layer budget by shrinking from the tail and recomputing `next_cursor`.
  Returns `{:error, :case_result_too_large, details}` if even 1 item cannot fit.
  """
  @spec fit_page(map(), keyword(), (map() -> boolean()) | nil) ::
          {:ok, map()} | {:error, :case_result_too_large, map()}
  def fit_page(page, serializer_opts, fit_fn \\ nil)

  def fit_page(%{entries: []} = page, serializer_opts, fit_fn) do
    result = Reads.format_page(page)
    checker = fit_fn || (&KnowledgeAPI.fits_tool_budget?(&1, serializer_opts))

    if checker.(result) do
      {:ok, result}
    else
      too_large(result, serializer_opts)
    end
  end

  def fit_page(%{entries: entries} = page, serializer_opts, fit_fn) do
    checker = fit_fn || (&KnowledgeAPI.fits_tool_budget?(&1, serializer_opts))
    total = length(entries)

    Enum.reduce_while(total..1//-1, :none, fn k, _acc ->
      candidate =
        Reads.format_page(%{
          entries: Enum.take(entries, k),
          has_more: page.has_more or k < total,
          query_fingerprint: page.query_fingerprint
        })

      if checker.(candidate) do
        {:halt, {:ok, candidate}}
      else
        {:cont, {:last, candidate}}
      end
    end)
    |> case do
      {:ok, fitted} -> {:ok, fitted}
      {:last, single} -> too_large(single, serializer_opts)
    end
  end

  defp shrink_or_defer(base, entries, page, fit_fn) do
    total = length(entries)

    Enum.reduce_while(total..1//-1, :none, fn k, _acc ->
      ctx_page =
        Reads.format_page(%{
          entries: Enum.take(entries, k),
          has_more: page.has_more or k < total,
          query_fingerprint: page.query_fingerprint
        })

      candidate = Map.put(base, :case_context, ctx_page)

      if safe_fits?(candidate, fit_fn) do
        {:halt, {:ok, candidate}}
      else
        {:cont, :none}
      end
    end)
    |> case do
      {:ok, fitted} -> fitted
      :none -> try_status_or_omit(base, "deferred", fit_fn)
    end
  end

  defp try_status_or_omit(base, status, fit_fn) do
    candidate = Map.put(base, :case_context, %{status: status})
    if safe_fits?(candidate, fit_fn), do: candidate, else: base
  end

  defp safe_fetch(fetch_fn) do
    case fetch_fn.() do
      {:ok, %{entries: _} = page} -> {:ok, page}
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp safe_fits?(candidate, fit_fn) do
    fit_fn.(candidate) == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp too_large(result, serializer_opts) do
    available = min(65_536, KnowledgeAPI.budget_limit())

    required =
      max(
        KnowledgeAPI.compact_json_bytes(result),
        KnowledgeAPI.tool_result_bytes(result, serializer_opts)
      )

    {:error, :case_result_too_large, %{required_bytes: required, available_bytes: available}}
  end
end
