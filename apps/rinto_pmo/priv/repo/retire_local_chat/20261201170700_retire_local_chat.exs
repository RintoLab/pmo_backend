defmodule RintoPMO.Repo.Migrations.RetireLocalChat do
  use Ecto.Migration

  # Explicit cutover only. Do not put this in the automatic migration path
  # while any running release still reads the local topic tables.
  def up do
    execute("""
    DELETE FROM links
    WHERE source_type IN ('message', 'conversation')
       OR target_type IN ('message', 'conversation')
    """)

    alter table(:document_revisions) do
      remove :source_conversation_id
    end

    alter table(:block_proposals) do
      remove :conversation_id
    end

    # PostgreSQL's default RESTRICT is intentional: any unaccounted reference
    # must abort the transaction, not take another business table with it.
    drop table(:message_refs)
    drop table(:messages)
    drop table(:conversations)
  end

  def down do
    raise "Local chat data cannot be reconstructed; restore the verified pre-cutover backup."
  end
end
