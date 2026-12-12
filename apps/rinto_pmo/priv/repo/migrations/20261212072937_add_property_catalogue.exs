defmodule RintoPMO.Repo.Migrations.AddPropertyCatalogue do
  use Ecto.Migration

  # Hard cut: drain all writers (including N-1 cleanup) before taking the backup.
  # There is no lossless down migration for empty keys, versions and ordering.
  @targets ~w(requirement document fact habit skill)
  @space "^[[:space:]\u0085\u00A0\u2007\u202F]|[[:space:]\u0085\u00A0\u2007\u202F]$"

  def up do
    execute """
    CREATE TABLE properties (
      id uuid PRIMARY KEY,
      name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND 128 AND name !~ '#{@space}'),
      name_norm text GENERATED ALWAYS AS (lower(name)) STORED UNIQUE,
      value_type text NOT NULL DEFAULT 'multi_select' CHECK (value_type = 'multi_select'),
      lock_version integer NOT NULL DEFAULT 1,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now(),
      UNIQUE (id, name)
    )
    """

    execute """
    ALTER TABLE labels
      ADD COLUMN property_id uuid,
      ADD COLUMN position integer NOT NULL DEFAULT 0,
      ADD COLUMN inserted_at timestamptz NOT NULL DEFAULT now(),
      ADD COLUMN updated_at timestamptz NOT NULL DEFAULT now()
    """

    flush()
    rows = repo().query!("SELECT name, value FROM labels").rows
    validate!(rows)
    snapshot!()
    backfill!(rows)
    verify!()

    drop index(:labels, [:name, :value])

    execute """
    ALTER TABLE labels
      ALTER COLUMN property_id SET NOT NULL,
      ADD CHECK (octet_length(name) BETWEEN 1 AND 128 AND name !~ '#{@space}'),
      ADD CHECK (octet_length(value) BETWEEN 1 AND 256 AND value !~ '#{@space}'),
      ADD CONSTRAINT labels_property_id_name_fkey FOREIGN KEY (property_id, name)
        REFERENCES properties(id, name) ON UPDATE CASCADE ON DELETE RESTRICT,
      ADD COLUMN value_norm text GENERATED ALWAYS AS (lower(value)) STORED,
      ADD CONSTRAINT labels_property_id_value_norm_unique UNIQUE (property_id, value_norm)
        DEFERRABLE INITIALLY DEFERRED
    """

    create index(:labels, [:property_id, :position, :id])
  end

  defp validate!(rows) do
    unless Enum.all?(rows, fn [k, v] -> canonical?(k, 128) and canonical?(v, 256) end),
      do: raise("noncanonical label")

    reject_rows!(
      "SELECT 1 FROM labels WHERE name ~ '#{@space}' OR value ~ '#{@space}'",
      "noncanonical label"
    )

    names = Enum.uniq_by(rows, &hd/1)
    unique!(names, fn [k, _] -> String.downcase(k) end, "key collision")

    reject_rows!(
      "SELECT 1 FROM labels GROUP BY lower(name) HAVING count(DISTINCT name) > 1",
      "key collision"
    )

    unique!(rows, fn [k, v] -> {String.downcase(k), String.downcase(v)} end, "option collision")

    reject_rows!(
      "SELECT 1 FROM labels GROUP BY lower(name), lower(value) HAVING count(*) > 1",
      "option collision"
    )
  end

  defp canonical?(s, max) do
    byte_size(s) in 1..max and String.valid?(s) and not String.contains?(s, <<0>>) and
      String.trim(s) == s
  end

  defp unique!(rows, by, reason) do
    if MapSet.size(MapSet.new(rows, by)) != length(rows), do: raise(reason)
  end

  defp snapshot! do
    repo().query!(
      "CREATE TEMP TABLE old_labels ON COMMIT DROP AS SELECT id,name,value FROM labels"
    )

    for target <- @targets do
      repo().query!(
        "CREATE TEMP TABLE old_#{target}_edges ON COMMIT DROP AS SELECT * FROM #{target}_labels"
      )
    end
  end

  defp backfill!(rows) do
    rows
    |> Enum.uniq_by(&hd/1)
    |> Enum.chunk_every(1000)
    |> Enum.each(fn batch ->
      keys = Enum.map(batch, fn [name, _] -> %{id: UUIDv7.bingenerate(), name: name} end)
      repo().insert_all("properties", keys, on_conflict: :nothing, conflict_target: [:name_norm])
    end)

    repo().query!("""
    WITH ranked AS (
      SELECT l.id, p.id AS property_id,
             row_number() OVER (PARTITION BY p.id ORDER BY l.value, l.id) - 1 AS position
      FROM old_labels l JOIN properties p ON p.name = l.name
    )
    UPDATE labels l SET property_id = r.property_id, position = r.position
    FROM ranked r WHERE r.id = l.id
    """)
  end

  defp verify! do
    reject_rows!(
      "SELECT 1 WHERE (SELECT count(*) FROM properties) <> (SELECT count(DISTINCT name) FROM old_labels)",
      "key count changed"
    )

    reject_rows!(
      """
      SELECT 1 FROM old_labels o FULL JOIN labels l USING (id)
      LEFT JOIN properties p ON p.id = l.property_id
      WHERE o.id IS NULL OR l.id IS NULL OR p.id IS NULL
         OR (o.name, o.value) IS DISTINCT FROM (l.name, l.value) OR p.name <> o.name
      """,
      "label mapping changed"
    )

    for target <- @targets do
      reject_rows!(
        """
        (SELECT * FROM old_#{target}_edges EXCEPT SELECT * FROM #{target}_labels)
        UNION ALL
        (SELECT * FROM #{target}_labels EXCEPT SELECT * FROM old_#{target}_edges)
        """,
        "binding set changed"
      )
    end
  end

  defp reject_rows!(sql, reason) do
    if repo().query!(sql <> " LIMIT 1").num_rows > 0, do: raise(reason)
  end
end
