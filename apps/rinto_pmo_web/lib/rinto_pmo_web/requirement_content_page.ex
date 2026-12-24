defmodule RintoPMOWeb.RequirementContentPage do
  @moduledoc false

  alias RintoPMO.{MCPCredentials, Repo}
  alias RintoPMO.Requirements.{Body, Requirement}
  alias RintoPMO.Reviews.Authority
  alias RintoPMOWeb.{DraftBookContentPage, Endpoint, Plugs.ActorToken}
  alias RintoPMOWeb.MCP.Capabilities

  @salt "requirement-current-content:v1"
  @max_age 300
  @max_inline_bytes 24_576

  def rest(conn, id) do
    case selectors(conn.query_string) do
      {:ok, %{page: "content"} = selected} ->
        read({:rest, ActorToken.draft_book_caller(conn)}, id, selected[:cursor])

      {:ok, %{}} ->
        :inline

      :error ->
        {:error, :bad_request}
    end
  end

  def selectors(""), do: {:ok, %{}}

  def selectors(query) do
    pairs = Enum.to_list(URI.query_decoder(query))

    case Enum.sort(pairs) do
      [{"page", "content"}] ->
        {:ok, %{page: "content"}}

      [{"cursor", cursor}, {"page", "content"}] when byte_size(cursor) in 1..2_048 ->
        {:ok, %{page: "content", cursor: cursor}}

      _ ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  def mcp(%{server: server, auth: auth}, id, cursor) do
    if Enum.any?(
         Capabilities.catalog(server).resource_templates,
         &(&1.key == Body.current_grant())
       ) do
      read({:mcp, auth.credential_id, auth.actor_id}, id, cursor)
    else
      {:error, :forbidden}
    end
  end

  def inline_mcp(payload) do
    if byte_size(JSON.encode!(payload)) <= @max_inline_bytes,
      do: {:ok, payload},
      else: {:error, :content_result_too_large, %{page: "content"}}
  end

  defp read(scope, id, cursor) do
    with {:ok, generation} <- authorize(scope) do
      result = page({scope, generation, id}, id, cursor)

      case authorize(scope) do
        {:ok, ^generation} -> result
        {:ok, _changed} -> {:error, :forbidden}
        error -> error
      end
    end
  end

  defp authorize({:mcp, credential, actor}),
    do: MCPCredentials.current_grant(credential, actor, Body.current_grant())

  defp authorize({:rest, {:web, _, generation} = caller}) do
    with {:ok, _} <- Authority.read(caller), do: {:ok, generation}
  end

  defp page({scope, _generation, _req_id} = binding, id, cursor) do
    with {:ok, body} <- read_current(id),
         snapshot = snapshot(body),
         {:ok, position} <- position(cursor, binding, snapshot),
         {fragments, next} <- DraftBookContentPage.fragment_parts(parts(body), position),
         :ok <- current?(id, snapshot) do
      payload = %{
        id: id,
        body_revision_id: body.body_revision_id,
        content_source: body.content_source,
        creator_id: body.creator_id,
        inserted_at: body.inserted_at,
        fragments: fragments,
        next_cursor: continuation(binding, snapshot, next)
      }

      payload =
        if match?({:rest, _}, scope) and is_binary(body.document_id) and
             is_binary(body.body_revision_id) do
          Map.merge(payload, %{
            content_document_id: body.document_id,
            document_revision_id: body.body_revision_id
          })
        else
          payload
        end

      {:ok, payload}
    end
  end

  defp read_current(id) do
    case Repo.get(Requirement, id) do
      nil -> {:error, :not_found}
      row -> Body.resolve(Repo, row, :current)
    end
  end

  defp current?(id, expected) do
    with {:ok, body} <- read_current(id) do
      if snapshot(body) == expected, do: :ok, else: {:error, :content_read_changed}
    end
  end

  defp snapshot(%{content_source: :dedicated, body_revision_id: id}), do: {:dedicated, id}

  defp snapshot(%{content_source: :legacy, title: title, description: text}),
    do: {:legacy, :crypto.hash(:sha256, :erlang.term_to_binary({title, text}))}

  defp parts(%{content_source: :dedicated, blocks: blocks}),
    do: Enum.map(blocks, &{&1.role, &1.content, &1.block_id})

  defp parts(body), do: [{:title, body.title, nil}, {:body, body.description, nil}]

  defp position(nil, _, _), do: {:ok, {0, 0}}

  defp position(token, binding, snapshot) when byte_size(token) in 1..2_048 do
    case Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: @max_age) do
      {:ok, {^binding, ^snapshot, position}} -> {:ok, position}
      {:ok, {^binding, _, _}} -> {:error, :content_read_changed}
      _ -> {:error, :bad_request}
    end
  end

  defp position(_, _, _), do: {:error, :bad_request}

  defp continuation(_, _, nil), do: nil

  defp continuation(binding, snapshot, next),
    do: Phoenix.Token.encrypt(Endpoint, @salt, {binding, snapshot, next})
end
