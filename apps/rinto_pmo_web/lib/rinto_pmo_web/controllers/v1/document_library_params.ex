defmodule RintoPMOWeb.V1.DocumentLibraryParams do
  @moduledoc false

  alias RintoPMO.Documents.Document

  @kinds Map.new(Document.kinds(), &{Atom.to_string(&1), &1})
  @sorts %{
    "revision_desc" => :revision_desc,
    "revision_asc" => :revision_asc,
    "title_asc" => :title_asc,
    "title_desc" => :title_desc
  }
  @max_label_ids_bytes 50 * 37 - 1
  @type invalid :: {:error, :bad_request, map()}

  @spec parse(map()) :: {:ok, map()} | invalid()
  def parse(params) do
    with {:ok, fields} <- fields(params),
         {:ok, labels} <- labels(params),
         {:ok, page} <- page(params) do
      {:ok, fields |> Map.merge(labels) |> Map.merge(page)}
    end
  end

  defp fields(%{"scope" => "native"} = params) do
    with :ok <- reject_legacy_filters(params),
         {:ok, category} <- category(params["category_id"]),
         {:ok, pin} <- boolean(params, "pin"),
         {:ok, locked} <- boolean(params, "locked"),
         {:ok, archived} <- boolean(params, "archived"),
         {:ok, name} <- name(params["name"] || params["q"]) do
      {:ok,
       %{
         scope: :native,
         category_id: category,
         locked: locked,
         archived: archived || false,
         pin: pin,
         name: name
       }}
    end
  end

  defp fields(params) do
    with {:ok, status} <-
           enum(params["status"], :status, %{"draft" => :draft, "formal" => :formal}),
         {:ok, kind} <- enum(params["kind"], :kind, @kinds),
         {:ok, pin} <- enum(params["pin"], :pin, %{"true" => true, "false" => false}),
         {:ok, name} <- name(params["name"]) do
      {:ok, %{status: status, kind: kind, pin: pin, name: name}}
    end
  end

  defp reject_legacy_filters(params) do
    case Enum.find(["kind", "status", "requirement_id"], &Map.has_key?(params, &1)) do
      nil -> :ok
      field -> invalid(field)
    end
  end

  defp boolean(params, field), do: enum(params[field], field, %{"true" => true, "false" => false})
  defp category("none"), do: {:ok, :none}
  defp category(nil), do: {:ok, nil}

  defp category(id) do
    case UUIDv7.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> invalid(:category_id)
    end
  end

  defp labels(params) do
    with {:ok, ids} <- label_ids(params["label_ids"]),
         {:ok, match} <-
           enum(params["label_match"], :label_match, %{"any" => "any", "all" => "all"}) do
      {:ok, %{label_ids: ids, label_match: match || "any"}}
    end
  end

  defp page(params) do
    with {:ok, sort} <- enum(params["sort"], :sort, @sorts),
         {:ok, limit} <- integer(params["limit"], :limit, 1..100, 20),
         {:ok, offset} <- integer(params["offset"], :offset, 0..2_147_483_647, 0) do
      {:ok, %{sort: sort || :revision_desc, limit: limit, offset: offset}}
    end
  end

  defp enum(nil, _field, _values), do: {:ok, nil}

  defp enum(value, field, values) do
    case Map.fetch(values, value) do
      {:ok, option} -> {:ok, option}
      :error -> invalid(field)
    end
  end

  defp name(nil), do: {:ok, nil}

  defp name(value) when is_binary(value) and byte_size(value) <= 1020 do
    if String.valid?(value) and not String.contains?(value, <<0>>) and String.length(value) <= 255 do
      case String.trim(value) do
        "" -> {:ok, nil}
        trimmed -> {:ok, trimmed}
      end
    else
      invalid(:name)
    end
  end

  defp name(_), do: invalid(:name)

  defp label_ids(nil), do: {:ok, []}

  defp label_ids(value) when is_binary(value) and byte_size(value) <= @max_label_ids_bytes do
    value
    |> String.split(",")
    |> Enum.reduce_while([], fn id, ids ->
      case Ecto.UUID.cast(id) do
        {:ok, uuid} when byte_size(id) == 36 -> {:cont, [uuid | ids]}
        _ -> {:halt, :invalid}
      end
    end)
    |> case do
      :invalid -> invalid(:label_ids)
      ids -> {:ok, Enum.uniq(ids)}
    end
  end

  defp label_ids(_), do: invalid(:label_ids)

  defp integer(nil, _field, _range, default), do: {:ok, default}

  defp integer(value, field, range, _default) when is_binary(value) and byte_size(value) <= 10 do
    with {number, ""} <- Integer.parse(value),
         true <- number in range do
      {:ok, number}
    else
      _ -> invalid(field)
    end
  end

  defp integer(_, field, _range, _default), do: invalid(field)
  defp invalid(field), do: {:error, :bad_request, %{field => ["is invalid"]}}
end
