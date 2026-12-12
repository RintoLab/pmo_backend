defmodule RintoPMO.Properties.Text do
  @moduledoc false

  alias RintoPMO.Repo

  # Unicode White_Space plus the database locale's POSIX space class. Match
  # the union in one pass, even when the two kinds alternate at a boundary.
  @space "[[:space:]\u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]"
  @edges "^#{@space}+|#{@space}+$"

  def filters(nil, nil), do: {:ok, nil, nil}
  def filters(nil, _value), do: {:error, :validation_error}

  def filters(name, value) when is_binary(name) and (is_binary(value) or is_nil(value)) do
    with {:ok, key, values} <- normalize(name, List.wrap(value)) do
      {:ok, key, List.first(values)}
    end
  end

  def filters(_, _), do: {:error, :validation_error}

  # nil denotes an omitted key on an options-only PATCH. Explicit nulls are
  # rejected by the write parser before reaching this point.
  def normalize(name, values) when is_binary(name) or is_nil(name) do
    raw = List.wrap(name) ++ values

    if Enum.all?(raw, &valid_raw?/1) do
      rows = convert(raw, not is_nil(name))
      {keys, options} = Enum.split(rows, if(is_nil(name), do: 0, else: 1))

      if Enum.all?(rows, &is_binary/1) do
        {:ok, List.first(keys), options}
      else
        {:error, :validation_error}
      end
    else
      {:error, :validation_error}
    end
  end

  defp valid_raw?(s) do
    is_binary(s) and byte_size(s) <= 4096 and String.valid?(s) and not String.contains?(s, <<0>>)
  end

  defp convert([], _), do: []

  defp convert(raw, has_name) do
    # One round trip per batch, preserving the caller's ID and position order.
    sql = """
    SELECT CASE WHEN normalized !~ $2
                 AND octet_length(normalized) BETWEEN 1 AND
                   (CASE WHEN i = 1 AND $3::boolean THEN 128 ELSE 256 END)
                THEN normalized END
    FROM (
      SELECT lower(regexp_replace(s, $2, '', 'g')) AS normalized, i
      FROM unnest($1::text[]) WITH ORDINALITY AS input(s, i)
    ) AS converted
    ORDER BY i
    """

    Repo.query!(sql, [raw, @edges, has_name]).rows |> Enum.map(&hd/1)
  end
end
