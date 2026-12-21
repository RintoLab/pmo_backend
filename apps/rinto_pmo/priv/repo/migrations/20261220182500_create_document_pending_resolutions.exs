defmodule RintoPMO.Repo.Migrations.CreateDocumentPendingResolutions do
  use Ecto.Migration

  def up do
    create table(:document_pending_resolutions, primary_key: false) do
      add :document_id, references(:documents, type: :uuid), primary_key: true
      add :pending_id, :uuid, primary_key: true
      add :source_actor_id, references(:actors, type: :uuid), null: false
      add :source_base_revision_id, :uuid, null: false
      add :source_copy_id, :uuid, null: false
      add :source_copy_version, :integer, null: false
      add :source_change, :map, null: false
      add :scope_binding_id, :uuid
      add :before_revision_id, :uuid, null: false
      add :after_revision_id, :uuid, null: false
      add :carrier_actor_id, references(:actors, type: :uuid), null: false
      add :carrier_copy_id, :uuid, null: false
      add :carrier_copy_version, :integer, null: false
      add :resolved_by_actor_id, references(:actors, type: :uuid), null: false
      add :outcome, :text, null: false
      add :result_copy_id, :uuid
      add :result_copy_version, :integer
      add :result_details, :map, null: false
      add :proposal_count, :integer, null: false
      add :pending_count, :integer, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    for field <- ~w(source_base_revision_id before_revision_id after_revision_id) do
      execute """
      ALTER TABLE document_pending_resolutions ADD CONSTRAINT pending_resolution_#{field}_fk
        FOREIGN KEY (document_id, #{field}) REFERENCES document_revisions(document_id, id)
      """
    end

    create constraint(:document_pending_resolutions, :pending_resolution_shape,
             check: """
             source_copy_version > 0 AND carrier_copy_version > 0
             AND proposal_count >= 0 AND pending_count >= 0
             AND source_actor_id = carrier_actor_id
             AND ((result_copy_id IS NULL AND result_copy_version IS NULL)
               OR (result_copy_id IS NOT NULL AND result_copy_version IS NOT NULL AND result_copy_version > 0))
             AND ((outcome = 'merged_published' AND before_revision_id <> after_revision_id)
               OR (outcome IN ('discarded', 'saved_by_author') AND before_revision_id = after_revision_id))
             AND (outcome <> 'saved_by_author' OR resolved_by_actor_id = source_actor_id)
             """
           )

    create index(:document_pending_resolutions, [:document_id, :inserted_at, :pending_id])

    execute """
    CREATE FUNCTION reject_pending_resolution_mutation() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'pending resolution facts are immutable' USING ERRCODE = '23000';
    END;
    $$
    """

    execute """
    CREATE TRIGGER pending_resolution_immutable
    BEFORE UPDATE OR DELETE ON document_pending_resolutions
    FOR EACH ROW EXECUTE FUNCTION reject_pending_resolution_mutation()
    """
  end

  def down do
    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM document_pending_resolutions) THEN
        RAISE EXCEPTION 'pending resolution history exists; preserve it and repair forward';
      END IF;
    END $$
    """

    drop table(:document_pending_resolutions)
    execute "DROP FUNCTION reject_pending_resolution_mutation()"
  end
end
