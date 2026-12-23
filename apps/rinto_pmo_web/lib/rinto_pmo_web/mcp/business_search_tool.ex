defmodule RintoPMOWeb.MCP.BusinessSearchTool do
  @moduledoc false

  alias RintoPMO.{BusinessKeywordSearch, MCPCredentials}
  alias RintoPMO.Reviews.Authority
  alias RintoPMOWeb.Endpoint
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @key "tool:business-search"
  @salt "business-search:mcp:business:v1"
  @max_age 300
  @requirements %{
    "draft_book_item" => [
      ~w(tool:draft_book-list),
      ~w(resource_template:rinto://draft_book/{id}),
      ~w(tool:draft_book-show_document)
    ],
    "requirement_body" => [
      ~w(tool:requirement_list),
      ~w(resource_template:rinto://requirement/{id})
    ],
    "fact" => [~w(tool:fact-list), ~w(tool:fact-show resource_template:rinto://fact/{id})],
    "habit" => [~w(tool:habit-list), ~w(tool:habit-show resource_template:rinto://habit/{id})]
  }

  def register(server), do: Tool.register(server, [tool()])

  defp tool do
    Tool.new("business-search", &call/2,
      description:
        "Search current authorized business bodies by literal keyword; each source needs its own read grants.",
      annotations: Tool.read_only(),
      input_schema:
        Schema.object(
          %{
            "q" =>
              Schema.string("Literal case-insensitive keyword; 1–4096 UTF-8 bytes after trimming"),
            "sources" => source_schema(),
            "limit" =>
              Schema.integer("Page size", minimum: 1, maximum: 50)
              |> Map.put("default", 20),
            "cursor" =>
              Schema.string("Continuation from this tool for the same credential and filters")
              |> Map.merge(%{"minLength" => 1, "maxLength" => 2048})
          },
          ~w(q sources)
        )
    )
  end

  defp source_schema do
    sources = BusinessKeywordSearch.sources()

    Schema.array("Distinct business sources", Schema.enum("Business source", sources),
      min_items: 1,
      max_items: length(sources)
    )
    |> Map.put("uniqueItems", true)
  end

  defp call(args, ctx) do
    Reply.run(fn -> search(Caller.requirement_caller(ctx), args) end)
  end

  def search(caller, args) do
    with {:ok, args} <- request(args),
         {:ok, scope} <- authorize(caller, args.sources),
         binding = cursor_binding(caller, scope, args),
         {:ok, previous} <- decode(args.cursor, binding),
         {:ok, {page, continuation, candidates}} <-
           BusinessKeywordSearch.page(args.q, scope.sources, args.limit, previous),
         :ok <- unchanged_scope(caller, args.sources, scope),
         :ok <- unchanged_page(args, previous, page, continuation, candidates),
         :ok <- unchanged_scope(caller, args.sources, scope) do
      {:ok, Map.put(page, :next_cursor, encode(binding, continuation))}
    end
  end

  defp cursor_binding({:mcp, actor, credential, published}, scope, args) do
    catalog =
      published |> Enum.sort() |> :erlang.term_to_binary() |> then(&:crypto.hash(:sha256, &1))

    {actor, credential, scope, catalog, args.sources, :crypto.hash(:sha256, args.q), args.limit}
  end

  defp authorize({:mcp, actor, credential, _} = caller, requested) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, @key),
         {:ok, generation} <- MCPCredentials.current_grant(credential, actor, @key) do
      applied = Enum.filter(requested, &source_allowed?(auth, &1))

      if applied == [],
        do: {:error, :forbidden},
        else: {:ok, %{generation: generation, sources: applied}}
    end
  end

  defp source_allowed?(auth, source) do
    @requirements
    |> Map.fetch!(source)
    |> Enum.all?(fn any -> Enum.any?(any, &Authority.allowed?(auth, &1)) end)
  end

  defp unchanged_scope(caller, requested, expected) do
    case authorize(caller, requested) do
      {:ok, ^expected} -> :ok
      {:ok, _} -> {:error, :forbidden}
      error -> error
    end
  end

  defp unchanged_page(args, previous, page, continuation, candidates) do
    if BusinessKeywordSearch.same_candidates?(page.applied_sources, candidates) do
      :ok
    else
      case BusinessKeywordSearch.page(args.q, page.applied_sources, args.limit, previous) do
        {:ok, {^page, ^continuation, _}} -> :ok
        {:error, :content_integrity_error} = error -> error
        _ -> {:error, :search_changed}
      end
    end
  end

  defp request(%{"q" => q, "sources" => sources} = args) when is_binary(q) and is_list(sources) do
    limit = Map.get(args, "limit", 20)
    cursor = args["cursor"]

    with true <- Map.keys(args) -- ~w(q sources limit cursor) == [],
         true <- is_integer(limit) and limit in 1..50,
         true <- is_nil(cursor) or is_binary(cursor),
         {:ok, q} <- trim_query(q),
         {:ok, ordered} <- ordered_sources(sources) do
      {:ok, %{q: q, sources: ordered, limit: limit, cursor: cursor}}
    else
      {:error, :validation_error, _} = error -> error
      _ -> {:error, :bad_request}
    end
  end

  defp request(_), do: {:error, :bad_request}

  defp trim_query(q) do
    with true <- String.valid?(q) and :binary.match(q, <<0>>) == :nomatch,
         trimmed = String.trim(q),
         true <- byte_size(trimmed) in 1..4096 do
      {:ok, trimmed}
    else
      _ ->
        {:error, :validation_error,
         %{q: ["must contain 1–4096 UTF-8 bytes after trimming and no NUL"]}}
    end
  end

  defp ordered_sources(sources) do
    ordered = Enum.filter(BusinessKeywordSearch.sources(), &(&1 in sources))
    if ordered != [] and length(ordered) == length(sources), do: {:ok, ordered}
  end

  defp decode(nil, _), do: {:ok, nil}

  defp decode(token, binding) when byte_size(token) in 1..2_048 do
    case Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: @max_age) do
      {:ok, {^binding, previous}} -> {:ok, previous}
      _ -> {:error, :bad_request}
    end
  end

  defp decode(_, _), do: {:error, :bad_request}
  defp encode(_, nil), do: nil
  defp encode(binding, previous), do: Phoenix.Token.encrypt(Endpoint, @salt, {binding, previous})
end
