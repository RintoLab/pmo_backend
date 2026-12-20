defmodule RintoPMO.Documents.ContentBlocks do
  @moduledoc false

  alias RintoPMO.Documents.{BlockOps, Markdown}

  def source(title, markdown) do
    with :ok <- validate_title(title),
         :ok <- validate_text(markdown, :markdown),
         :ok <- validate_nonblank(title, markdown),
         {:ok, parts} <- Markdown.split_source(markdown) do
      {:ok, %{title: title, body: parts}}
    end
  end

  def initialize(%{title: title, body: parts}, creator_id) do
    [block(:title, title, creator_id) | Enum.map(parts, &block(:body, &1, creator_id))]
  end

  def edit([%{role: :title} = title | body], attrs, actor_id) do
    next_title = Map.get(attrs, "title", title.content)

    with :ok <- validate_title(next_title),
         {:ok, entries, refs} <- apply_ops(body, Map.get(attrs, "block_ops", []), actor_id),
         :ok <- validate_nonblank(next_title, Enum.map_join(entries, & &1.content)) do
      title = entry(title, :title)

      title =
        if title.content == next_title,
          do: title,
          else: %{title | content: next_title, actor_id: actor_id}

      {:ok, [title | Enum.map(entries, &entry(&1, :body))], refs}
    end
  end

  def title_and_markdown([%{role: :title, content: title} | body]),
    do: {title, Enum.map_join(body, & &1.content)}

  defp apply_ops(body, ops, actor_id) when is_list(ops) do
    body = Enum.map(body, &Map.take(&1, [:block_id, :actor_id, :content]))

    ops
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, body, %{}}, fn {op, index}, {:ok, entries, refs} ->
      case apply_one(entries, refs, op, actor_id) do
        {:ok, _, _} = result ->
          {:cont, result}

        {:error, reason} ->
          {:halt, {:error, :validation_error, %{operation_index: index, reason: reason}}}
      end
    end)
  end

  defp apply_ops(_body, _ops, _actor_id), do: invalid(:block_ops, "must be an array")

  defp apply_one(entries, refs, %{"op" => name} = attrs, actor_id) do
    with {:ok, attrs} <- anchor(name, attrs, refs),
         {:ok, attrs, refs} <- identify(name, attrs, refs),
         {:ok, attrs} <- content(name, attrs, actor_id),
         {:ok, changed} <- BlockOps.apply(entries, [attrs]) do
      {:ok, changed, refs}
    else
      {:error, :invalid_block_op, %{reason: reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_one(_entries, _refs, _op, _actor_id), do: {:error, "an operation object is required"}

  defp anchor(name, attrs, refs) when name in ["insert_after", "move_after"] do
    case {Map.fetch(attrs, "after_block_id"), Map.fetch(attrs, "after_client_ref")} do
      {{:ok, _id}, :error} ->
        {:ok, attrs}

      {:error, {:ok, ref}} ->
        case Map.fetch(refs, ref) do
          {:ok, id} ->
            {:ok, attrs |> Map.delete("after_client_ref") |> Map.put("after_block_id", id)}

          :error ->
            {:error, "after_client_ref must name an earlier insertion"}
        end

      _ ->
        {:error, "provide exactly one predecessor"}
    end
  end

  defp anchor(_name, attrs, _refs), do: {:ok, attrs}

  defp identify("insert_after", %{"client_ref" => ref} = attrs, refs)
       when is_binary(ref) and ref != "" do
    if Map.has_key?(attrs, "block_id") or Map.has_key?(refs, ref) do
      {:error, "insertions require a unique client_ref and forbid client-supplied block_id"}
    else
      id = UUIDv7.generate()
      {:ok, Map.put(attrs, "block_id", id), Map.put(refs, ref, id)}
    end
  end

  defp identify("insert_after", _attrs, _refs), do: {:error, "client_ref is required"}
  defp identify(_name, attrs, refs), do: {:ok, attrs, refs}

  defp content(name, %{"content" => value} = attrs, actor_id)
       when name in ["insert_after", "update"] do
    if valid_text?(value),
      do: {:ok, Map.put(attrs, "actor_id", actor_id)},
      else: {:error, "content must be UTF-8 text without NUL"}
  end

  defp content(name, _attrs, _actor_id) when name in ["insert_after", "update"],
    do: {:error, "content is required"}

  defp content(_name, attrs, _actor_id), do: {:ok, attrs}

  defp validate_title(title) do
    if valid_text?(title) and not String.contains?(title, ["\r", "\n"]),
      do: :ok,
      else: invalid(:title, "must be single-line UTF-8 text without NUL")
  end

  defp validate_text(value, field) do
    if valid_text?(value), do: :ok, else: invalid(field, "must be UTF-8 text without NUL")
  end

  defp validate_nonblank(title, markdown) do
    if String.trim(title) == "" and String.trim(markdown) == "",
      do: invalid(:content, "title and body cannot both be blank"),
      else: :ok
  end

  defp valid_text?(text) do
    is_binary(text) and String.valid?(text) and :binary.match(text, <<0>>) == :nomatch
  end

  defp invalid(field, reason), do: {:error, :validation_error, %{field => [reason]}}

  defp block(role, content, actor_id),
    do: %{role: role, block_id: UUIDv7.generate(), actor_id: actor_id, content: content}

  defp entry(block, role),
    do: %{role: role, block_id: block.block_id, actor_id: block.actor_id, content: block.content}
end
