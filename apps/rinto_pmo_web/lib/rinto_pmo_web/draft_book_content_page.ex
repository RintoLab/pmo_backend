defmodule RintoPMOWeb.DraftBookContentPage do
  @moduledoc false

  alias RintoPMO.{Actors, MCPCredentials, Reviews}
  alias RintoPMOWeb.{Endpoint, Plugs.ActorToken}
  alias RintoPMOWeb.MCP.Capabilities

  @salt "draft-book-current-content:v1"
  @max_age 300
  @page_bytes 8_192
  @max_inline_bytes 24_576
  @paging_fields ~w(page cursor revision_id version base_version)

  def inline_mcp(%{markdown: markdown}, _project) when byte_size(markdown) > @max_inline_bytes,
    do: too_large()

  def inline_mcp(document, project) do
    # Bound encoded size: control characters and quotes can expand in JSON.
    response = project.(document)

    if byte_size(JSON.encode!(response)) <= @max_inline_bytes,
      do: {:ok, response},
      else: too_large()
  end

  defp too_large, do: {:error, :content_result_too_large, %{page: "content"}}

  def rest(conn, entry, book, item) do
    keys = conn.query_string |> URI.query_decoder() |> Enum.map(&elem(&1, 0))
    paging = Enum.filter(keys, &(&1 in @paging_fields))

    cond do
      paging == [] ->
        :inline

      Enum.sort(paging) in [["page"], ["cursor", "page"]] and
          conn.query_params["page"] == "content" ->
        actor = ActorToken.current_actor!(conn)
        scope = {:actor_token, actor.id, conn.private[:actor_token_generation]}
        reader = if entry == :worksets, do: :workset_id, else: :review_id
        read(entry, reader, scope, book, item, conn.query_params["cursor"])

      true ->
        invalid_cursor()
    end
  end

  def reject_history_paging(conn) do
    if Enum.any?(conn.query_params, fn {key, _} -> key in ["page", "cursor"] end),
      do: invalid_cursor(),
      else: :ok
  end

  def mcp(ctx, book, item, cursor) do
    if Capabilities.tool_available?(ctx, "draft_book-show_document") do
      %{credential_id: credential_id, actor_id: actor_id} = ctx.auth
      scope = {:mcp, credential_id, actor_id}
      read(:mcp, :draft_book_id, scope, book, item, cursor)
    else
      {:error, :forbidden}
    end
  end

  defp read(entry, parent_field, scope, book, item, cursor) do
    with {:ok, generation} <- authorized(scope) do
      binding = {entry, scope, generation, book, item}
      result = packet(entry, parent_field, book, item, cursor, binding)

      with :ok <- still_authorized(scope, generation), do: result
    end
  end

  defp packet(entry, parent_field, book, item, cursor, binding) do
    with {:ok, revision} <- Reviews.current_revision(book, item),
         {:ok, position} <- position(cursor, binding, revision.id),
         {fragments, next} <- fragment(revision, position),
         :ok <- still_current(book, item, revision.version) do
      payload = %{
        parent_field => book,
        :id => item,
        :revision_id => revision.id,
        :version => revision.version,
        :content_source => revision.content_source,
        :creator_id => revision.creator_id,
        :inserted_at => revision.inserted_at,
        :fragments => fragments,
        :next_cursor => cursor_for(next, binding, revision.id)
      }

      payload =
        if entry in [:worksets, :reviews] and is_binary(revision.content_document_id) and
             is_binary(revision.document_revision_id) do
          Map.merge(payload, %{
            content_document_id: revision.content_document_id,
            document_revision_id: revision.document_revision_id
          })
        else
          payload
        end

      {:ok, payload}
    end
  end

  defp still_current(book, item, expected_version) do
    case Reviews.current_version(book, item) do
      ^expected_version -> :ok
      nil -> {:error, :not_found}
      _ -> {:error, :content_read_changed}
    end
  end

  defp still_authorized(scope, generation) do
    case authorized(scope) do
      {:ok, ^generation} -> :ok
      {:ok, _} -> {:error, :forbidden}
      error -> error
    end
  end

  defp authorized({:mcp, credential, actor}),
    do: MCPCredentials.current_grant(credential, actor, "tool:draft_book-show_document")

  defp authorized({:actor_token, actor_id, generation}) when is_binary(generation) do
    if ActorToken.current_generation() == generation and
         match?(%{id: ^actor_id, enabled: true, archived_at: nil}, Actors.get_owner()) do
      {:ok, generation}
    else
      {:error, :unauthorized}
    end
  end

  defp authorized({:actor_token, _, _}), do: {:error, :unauthorized}

  defp position(nil, _binding, _revision), do: {:ok, {0, 0}}

  defp position(token, binding, revision) when byte_size(token) in 1..2_048 do
    case Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: @max_age) do
      {:ok, {^binding, ^revision, {block, byte}}} -> {:ok, {block, byte}}
      {:ok, {^binding, _previous, _position}} -> {:error, :content_read_changed}
      _ -> invalid_cursor()
    end
  end

  defp position(_token, _binding, _revision), do: invalid_cursor()

  defp cursor_for(nil, _, _), do: nil

  defp cursor_for(position, binding, revision),
    do: Phoenix.Token.encrypt(Endpoint, @salt, {binding, revision, position})

  defp fragment(revision, position), do: fragment_parts(parts(revision), position)

  @doc false
  def fragment_parts(parts, {part, offset}) do
    parts
    |> Enum.with_index()
    |> Enum.drop(part)
    |> collect(@page_bytes, offset, [])
  end

  defp parts(%{content_source: :dedicated, blocks: blocks}),
    do: Enum.map(blocks, &{&1.role, &1.content, &1.block_id})

  defp parts(revision), do: [{:title, revision.title, nil}, {:body, revision.markdown, nil}]

  defp collect([], _budget, _offset, parts), do: {Enum.reverse(parts), nil}

  defp collect([{{_, "", _}, _} | rest], budget, 0, parts), do: collect(rest, budget, 0, parts)

  defp collect([{{role, text, block_id}, pos} | rest], budget, offset, parts) do
    limit = min(byte_size(text), offset + budget)
    stop = codepoint_boundary(text, limit)

    if stop == offset do
      {Enum.reverse(parts), {pos, offset}}
    else
      bytes = stop - offset

      chunk = %{
        role: role,
        position: pos,
        start_byte: offset,
        end_byte: stop,
        text: binary_part(text, offset, bytes)
      }

      chunk = if block_id, do: Map.put(chunk, :block_id, block_id), else: chunk

      if stop == byte_size(text),
        do: collect(rest, budget - bytes, 0, [chunk | parts]),
        else: {Enum.reverse([chunk | parts]), {pos, stop}}
    end
  end

  defp codepoint_boundary(text, limit) when limit == byte_size(text), do: limit

  defp codepoint_boundary(text, limit) do
    if :binary.at(text, limit) in 128..191,
      do: codepoint_boundary(text, limit - 1),
      else: limit
  end

  defp invalid_cursor,
    do:
      {:error, :bad_request,
       %{cursor: ["use the cursor only with its original current-content reader"]}}
end
