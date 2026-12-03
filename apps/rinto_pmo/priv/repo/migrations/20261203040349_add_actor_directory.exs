defmodule RintoPMO.Repo.Migrations.AddActorDirectory do
  use Ecto.Migration

  def up do
    alter table(:actors) do
      add :source, :string
      add :archived_at, :utc_datetime_usec
    end

    # Keep the actor that the installation token already resolved to. Other
    # rows are not identities in the new directory, but FK references stay
    # intact until document attribution is migrated separately.
    execute """
    UPDATE actors
    SET source = 'human'
    WHERE id = (
      SELECT id FROM actors
      WHERE kind = 'human'
      ORDER BY inserted_at ASC, id ASC
      LIMIT 1
    )
    """

    create unique_index(:actors, [:source], where: "source = 'human'", name: :actors_one_human)

    create constraint(:actors, :actors_directory_source_kind,
             check: """
             source IS NULL
             OR (NOT "default" AND (
               (source = 'human' AND kind = 'human' AND archived_at IS NULL)
               OR (source = 'multica' AND kind = 'agent' AND enabled = (archived_at IS NULL))
             ))
             """
           )
  end

  def down do
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM actors WHERE source = 'multica') THEN
        RAISE EXCEPTION 'Cannot roll back actor directory after Multica identities have been synced';
      END IF;
    END
    $$
    """

    drop constraint(:actors, :actors_directory_source_kind)
    drop index(:actors, [:source], name: :actors_one_human)

    alter table(:actors) do
      remove :archived_at
      remove :source
    end
  end
end
