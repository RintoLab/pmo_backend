defmodule RintoPMOWeb.MCP.KnowledgeRead do
  @moduledoc false

  alias RintoPMO.Cases.Access
  alias RintoPMO.Knowledge.CaseDetails
  alias RintoPMO.MCPCredentials
  alias RintoPMOWeb.{KnowledgeAPI, KnowledgeRevisionPage}
  alias RintoPMOWeb.MCP.{Caller, Schema}

  @case_detail_keys ["tool:case-show", "resource_template:rinto://case/{id}"]
  @selector_keys ~w(view include_revisions page revision_id cursor)a
  @keys Map.new(@selector_keys, &{Atom.to_string(&1), &1})

  def schema(type) do
    Schema.object(
      %{
        "id" => Schema.uuid("#{type} record ID"),
        "view" =>
          Schema.enum(
            "Essential returns a bounded summary for dedicated knowledge. Full returns source and audit; use content pages for large revisions.",
            ~w(essential full)
          ),
        "include_revisions" =>
          Schema.boolean(
            "Explicitly allow history or exact revisions; default to effective only."
          ),
        "page" =>
          Schema.enum(
            "Use with include_revisions=true. Content requires view=full and revision_id.",
            ~w(history content)
          ),
        "revision_id" =>
          Schema.uuid("Select exactly this revision, with include_revisions=true and view=full."),
        "cursor" =>
          Map.put(
            Schema.string("Continuation issued for the same page, input and credential."),
            "maxLength",
            2048
          )
      },
      ["id"]
    )
  end

  def tool(type, %{"id" => id} = args, context) do
    selectors =
      Map.new(Map.delete(args, "id"), fn {key, value} -> {Map.fetch!(@keys, key), value} end)

    read(:tool, type, id, selectors, context)
  end

  def template(type, id, selectors, context), do: read(:template, type, id, selectors, context)

  def uri_selectors(terms) do
    with {:ok, selectors} <- Enum.reduce_while(terms, {:ok, %{}}, &selector/2),
         true <- valid?(selectors) do
      {:ok, selectors}
    else
      _ -> :error
    end
  end

  def uri_query(selectors) do
    @selector_keys
    |> Enum.flat_map(fn key ->
      if Map.has_key?(selectors, key), do: [{key, selectors[key]}], else: []
    end)
    |> URI.encode_query()
  end

  defp selector(term, {:ok, selected}) do
    case String.split(term, "=", parts: 2) do
      ["include_revisions", "true"] ->
        put_selector(selected, :include_revisions, true)

      ["view", "full"] ->
        put_selector(selected, :view, "full")

      [name, value] when name in ~w(page revision_id cursor) ->
        put_selector(selected, Map.fetch!(@keys, name), value)

      _ ->
        {:halt, :error}
    end
  end

  defp put_selector(selected, key, value) do
    if Map.has_key?(selected, key),
      do: {:halt, :error},
      else: {:cont, {:ok, Map.put(selected, key, value)}}
  end

  defp valid?(selectors) do
    valid_selector_values?(selectors) and valid_selection?(selectors)
  end

  defp valid_selector_values?(selectors) do
    selectors[:view] in [nil, "essential", "full"] and
      selectors[:include_revisions] in [nil, false, true] and valid_cursor?(selectors[:cursor])
  end

  defp valid_cursor?(nil), do: true

  defp valid_cursor?(cursor) when is_binary(cursor) and byte_size(cursor) in 1..2048,
    do: Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, cursor)

  defp valid_cursor?(_), do: false

  defp valid_selection?(%{page: "history", include_revisions: true} = args),
    do: not is_map_key(args, :revision_id)

  defp valid_selection?(%{
         page: "content",
         include_revisions: true,
         view: "full",
         revision_id: rid
       }),
       do: uuid?(rid)

  defp valid_selection?(%{include_revisions: true, view: "full", revision_id: rid} = args),
    do: not is_map_key(args, :page) and not is_map_key(args, :cursor) and uuid?(rid)

  defp valid_selection?(args),
    do: not Enum.any?([:page, :cursor, :revision_id], &Map.has_key?(args, &1))

  defp uuid?(rid) when is_binary(rid) and byte_size(rid) == 36,
    do: match?({:ok, _}, Ecto.UUID.cast(rid))

  defp uuid?(_), do: false

  defp read(channel, type, id, selectors, context) do
    {:mcp, actor, credential, published} = Caller.requirement_caller(context)
    key = grant(channel, type)

    with true <- MapSet.member?(published, key),
         {:ok, generation} <- MCPCredentials.current_grant(credential, actor, key),
         {:ok, case_key} <-
           precheck_case_grant(selectors, credential, actor, published, generation) do
      scope = {:mcp, channel, actor, credential, generation, selectors[:view]}
      result = snapshot(scope, type, id, selectors, context, key, case_key)

      with :ok <- confirm_grant(credential, actor, key, generation),
           :ok <- confirm_case_grant(credential, actor, case_key, generation) do
        finalize(result, context, selectors)
      end
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  defp precheck_case_grant(selectors, credential, actor, published, generation) do
    if single_show?(selectors) do
      published_case_keys = Enum.filter(@case_detail_keys, &MapSet.member?(published, &1))
      find_case_grant(published_case_keys, credential, actor, generation)
    else
      {:ok, nil}
    end
  end

  defp find_case_grant([], _credential, _actor, _generation), do: {:ok, nil}

  defp find_case_grant([key | rest], credential, actor, generation) do
    case MCPCredentials.current_grant(credential, actor, key) do
      {:ok, ^generation} -> {:ok, key}
      {:ok, _changed} -> {:error, :forbidden}
      {:error, :forbidden} -> find_case_grant(rest, credential, actor, generation)
      error -> error
    end
  end

  defp confirm_grant(credential, actor, key, generation) do
    case MCPCredentials.current_grant(credential, actor, key) do
      {:ok, ^generation} -> :ok
      {:ok, _changed} -> {:error, :forbidden}
      error -> error
    end
  end

  defp confirm_case_grant(_credential, _actor, nil, _generation), do: :ok

  defp confirm_case_grant(credential, actor, key, generation),
    do: confirm_grant(credential, actor, key, generation)

  defp single_show?(selectors),
    do: not is_map_key(selectors, :page) and not is_map_key(selectors, :revision_id)

  defp grant(:tool, type), do: "tool:#{type}-show"
  defp grant(:template, type), do: "resource_template:rinto://#{type}/{id}"

  defp snapshot(scope, type, id, selectors, context, key, case_key) do
    if valid?(selectors),
      do: selected(scope, type, id, selectors, context, key, case_key),
      else: {:error, :bad_request}
  end

  defp selected(scope, type, id, %{page: "history"} = selectors, _context, _key, _case_key),
    do: KnowledgeRevisionPage.history(scope, type, id, Map.take(selectors, [:cursor]))

  defp selected(scope, type, id, %{revision_id: rid} = selectors, _context, _key, _case_key),
    do: KnowledgeRevisionPage.exact(scope, type, id, rid, Map.take(selectors, [:page, :cursor]))

  defp selected(_scope, type, id, selectors, context, key, case_key) do
    keys = if case_key, do: [key, case_key], else: [key]
    access = Access.mcp(Caller.actor(context), keys)
    CaseDetails.mcp(type, Map.put(selectors, :id, id), access)
  end

  # Single-object Fact/Habit show (and one-layer linked Cases) have no app-layer
  # response size cap. Paged history and exact single-revision views keep their
  # bounded RINTO-22 wire contracts.
  defp finalize(result, context, selectors) do
    if single_show?(selectors), do: result, else: budget(result, context, selectors)
  end

  defp budget(result, context, selectors) do
    case KnowledgeAPI.within_budget(result, :knowledge_result_too_large,
           protocol_version: context.negotiated_protocol_version
         ) do
      {:error, :knowledge_result_too_large, details} = error ->
        cond do
          selectors[:revision_id] && !selectors[:page] ->
            {:error, :knowledge_result_too_large, Map.put(details, :page, "content")}

          selectors[:include_revisions] && !selectors[:page] ->
            {:error, :knowledge_result_too_large, Map.put(details, :page, "history")}

          true ->
            error
        end

      other ->
        other
    end
  end
end
