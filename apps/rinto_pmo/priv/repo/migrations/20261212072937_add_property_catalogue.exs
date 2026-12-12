defmodule RintoPMO.Repo.Migrations.AddPropertyCatalogue do
  use Ecto.Migration

  # The previous release can still clean up unbound options. Drain it first.
  # There is no lossless down migration for empty keys, versions or ordering.
  @tables ~w(labels requirement_labels document_labels fact_labels habit_labels skill_labels)

  def up do
    execute "LOCK TABLE #{Enum.join(@tables, ", ")} IN ACCESS EXCLUSIVE MODE"

    for table <- @tables do
      execute """
      DO $$
      BEGIN
        IF EXISTS (SELECT FROM #{table}) THEN
          RAISE EXCEPTION 'RINTO-268 requires an empty #{table} table; nothing was deleted';
        END IF;
      END $$
      """
    end

    execute """
    CREATE TABLE properties (
      id uuid PRIMARY KEY,
      name text NOT NULL UNIQUE CHECK (#{canonical("name", 128)}),
      value_type text NOT NULL DEFAULT 'multi_select' CHECK (value_type = 'multi_select'),
      lock_version integer NOT NULL DEFAULT 1,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now(),
      UNIQUE (id, name)
    )
    """

    drop index(:labels, [:name, :value])

    execute """
    ALTER TABLE labels
      ADD COLUMN property_id uuid NOT NULL,
      ADD COLUMN position integer NOT NULL DEFAULT 0,
      ADD COLUMN inserted_at timestamptz NOT NULL DEFAULT now(),
      ADD COLUMN updated_at timestamptz NOT NULL DEFAULT now(),
      ADD CHECK (#{canonical("name", 128)}),
      ADD CHECK (#{canonical("value", 256)}),
      ADD CONSTRAINT labels_property_id_name_fkey FOREIGN KEY (property_id, name)
        REFERENCES properties(id, name) ON UPDATE CASCADE ON DELETE RESTRICT,
      ADD CONSTRAINT labels_property_id_value_unique UNIQUE (property_id, value)
        DEFERRABLE INITIALLY DEFERRED
    """

    create index(:labels, [:property_id, :position, :id])
  end

  defp canonical(column, limit) do
    """
    #{column} = lower(#{column}) AND octet_length(#{column}) BETWEEN 1 AND #{limit}
    AND #{column} !~ '^[[:space:]]|[[:space:]]$'
    """
  end
end
