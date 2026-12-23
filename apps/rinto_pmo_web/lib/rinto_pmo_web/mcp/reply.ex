defmodule RintoPMOWeb.MCP.Reply do
  @moduledoc """
  Turns what a context answers into what a tool returns.

  A refusal from the domain -- a task somebody else claimed, a stale revision,
  a field that does not validate -- is a tool *result* marked as an error, with
  the server's own wording:

      server returned 409 (task_already_claimed): The task is already claimed.

  Not a protocol error: the model is the one that has to decide what to do
  about a conflict, so it has to be able to read it. Nothing here retries or
  rewrites one.

  The codes, statuses and messages are `RintoPMOWeb.ErrorJSON`'s, and changeset
  errors go through `RintoPMOWeb.ChangesetJSON` -- the catalog the REST API
  answers from -- so a refusal reads the same over both.
  """

  alias FastestMCP.Tools.Result
  alias RintoPMOWeb.ErrorJSON

  # Limit error details: one bad block in a long
  # document can produce a detail per field.
  @max_details 10

  # Binding grants do not grant read access to catalogue metadata.
  def label_write({:ok, %{id: _} = label}), do: {:ok, Map.take(label, [:id, :name, :value])}
  def label_write({:ok, %{unbound: _}} = result), do: result

  def label_write({:ok, %{result: "committed"} = receipt}),
    do: {:ok, Map.take(receipt, [:result])}

  def label_write({:error, code, _details}), do: label_write({:error, code})

  def label_write({:error, code}),
    do: Result.new(nil, structured_content: %{code: code}, is_error: true)

  @doc """
  Runs `fun`, answering its `{:ok, value}` or bare value as is and any refusal
  as an error result.

  A missing row and an id that is not a UUID raise inside the contexts' `get!`
  functions; REST answers those 404 and 400 through `Plug.Exception`, and so
  does this.
  """
  @spec run((-> term())) :: term()
  def run(fun) do
    case fun.() do
      {:ok, value} ->
        value

      {:error, %Ecto.Changeset{} = changeset} ->
        refusal(:validation_error, changeset_details(changeset))

      {:error, code} when is_atom(code) ->
        refusal(code, %{})

      {:error, code, details} when is_atom(code) and is_map(details) ->
        refusal(code, details)

      value ->
        value
    end
  rescue
    Ecto.NoResultsError -> refusal(:not_found, %{})
    Ecto.Query.CastError -> refusal(:bad_request, %{})
  end

  @doc "An error result the model reads, for a refusal this layer makes itself."
  @spec input_error(String.t()) :: Result.t()
  def input_error(message), do: Result.new("input: " <> message, is_error: true)

  @doc """
  A view's map with string keys, as a client of `/api/v1` receives it.

  Formatters consume the same shape as REST clients.
  """
  @spec as_json(map()) :: map()
  def as_json(view), do: view |> JSON.encode!() |> JSON.decode!()

  @doc """
  An error result the model reads, for a refusal this layer makes itself.

  The wording is the REST API's, so a refusal made here reads like the one the
  same request would get over HTTP.
  """
  @spec error(atom(), map()) :: Result.t()
  def error(code, details \\ %{}) do
    status = ErrorJSON.status!(code)
    %{message: message} = ErrorJSON.render("#{status}.json", %{code: code, details: details})

    lines = flatten(as_json(details), "")

    text =
      ["server returned #{status} (#{code}): #{message}"]
      |> Enum.concat(lines |> Enum.take(@max_details) |> Enum.map(&("  " <> &1)))
      |> Enum.concat(more(length(lines)))
      |> Enum.join("\n")

    Result.new(text, is_error: true)
  end

  @doc false
  def structured_error(code, details \\ %{}) do
    %{error(code, details) | structured_content: Map.merge(details, %{code: code})}
  end

  defp refusal(code, details), do: error(code, details)

  defp more(count) when count > @max_details, do: ["  ... and #{count - @max_details} more"]
  defp more(_count), do: []

  defp changeset_details(changeset), do: RintoPMOWeb.ChangesetJSON.translate_errors(changeset)

  # `field: message` lines, nested by association. A string list is a leaf, not a list to index.
  defp flatten(value, path) when is_map(value) do
    Enum.flat_map(value, fn {field, nested} -> flatten(nested, join(path, field)) end)
  end

  defp flatten(items, path) when is_list(items) do
    if Enum.all?(items, &is_binary/1) do
      if items == [], do: [], else: [label(path, Enum.join(items, ", "))]
    else
      items
      |> Enum.with_index()
      |> Enum.flat_map(fn {nested, index} -> flatten(nested, "#{path}[#{index}]") end)
    end
  end

  defp flatten(nil, _path), do: []
  defp flatten(text, path) when is_binary(text), do: [label(path, text)]
  defp flatten(scalar, path), do: [label(path, JSON.encode!(scalar))]

  defp join("", field), do: to_string(field)
  defp join(path, field), do: "#{path}.#{field}"

  defp label("", text), do: text
  defp label(path, text), do: "#{path}: #{text}"
end
