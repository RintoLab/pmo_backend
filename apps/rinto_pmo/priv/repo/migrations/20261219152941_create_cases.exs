defmodule RintoPMO.Repo.Migrations.CreateCases do
  use Ecto.Migration

  def up do
    # Foreign keys acquire SHARE ROW EXCLUSIVE on actors, facts and labels until commit.
    # Bound lock wait so a busy writer never queues behind an unbounded migration wait.
    execute "SET LOCAL lock_timeout = '5s'"

    create table(:cases, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :title, :text, null: false
      add :conditions, :text, null: false
      add :options, {:array, :text}, null: false
      add :decision, :text, null: false
      add :rationale, :text, null: false
      add :decided_by, :jsonb, null: false
      add :sources, {:array, :map}, null: false
      add :seq, :bigint, null: false, default: 1
      add :created_at, :utc_datetime_usec, null: false
      add :created_by, references(:actors, type: :binary_id, on_delete: :restrict), null: false
      add :channel, :text, null: false
      add :pending_delete_actor_id, references(:actors, type: :binary_id, on_delete: :restrict)
      add :pending_delete_channel, :text
      add :pending_delete_at, :utc_datetime_usec
    end

    create constraint(:cases, :cases_title_length,
             check:
               "(octet_length(title) > 0 AND octet_length(title) <= 240 AND btrim(title) <> '') IS TRUE"
           )

    create constraint(:cases, :cases_nonblank_body,
             check:
               "(btrim(conditions) <> '' AND btrim(decision) <> '' AND btrim(rationale) <> '') IS TRUE"
           )

    create constraint(:cases, :cases_options_count,
             check: "(cardinality(options) BETWEEN 1 AND 12) IS TRUE"
           )

    create constraint(:cases, :cases_sources_count,
             check: "(cardinality(sources) BETWEEN 1 AND 12) IS TRUE"
           )

    create constraint(:cases, :cases_decided_by_shape,
             check:
               "(jsonb_typeof(decided_by) = 'object' AND (decided_by ? 'mode') AND " <>
                 "(decided_by->>'mode') IS NOT NULL AND " <>
                 "(decided_by->>'mode') IN ('human', 'agent', 'joint')) IS TRUE"
           )

    create constraint(:cases, :cases_seq_positive, check: "(seq >= 1) IS TRUE")

    create constraint(:cases, :cases_channel_valid, check: "(channel IN ('web', 'mcp')) IS TRUE")

    create constraint(:cases, :cases_pending_delete_consistent,
             check:
               "((pending_delete_actor_id IS NULL AND pending_delete_channel IS NULL AND pending_delete_at IS NULL) OR " <>
                 "(pending_delete_actor_id IS NOT NULL AND pending_delete_channel IS NOT NULL AND " <>
                 "pending_delete_channel IN ('web', 'mcp') AND pending_delete_at IS NOT NULL)) IS TRUE"
           )

    create index(:cases, ["created_at DESC", "id DESC"], name: :cases_created_at_id_idx)

    create index(:cases, ["created_at DESC", "id DESC"],
             where: "pending_delete_at IS NOT NULL",
             name: :cases_pending_delete_true_idx
           )

    create index(:cases, ["created_at DESC", "id DESC"],
             where: "pending_delete_at IS NULL",
             name: :cases_pending_delete_false_idx
           )

    create table(:case_edits, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :case_id, references(:cases, type: :binary_id, on_delete: :delete_all), null: false
      add :seq, :bigint, null: false
      add :actor_id, references(:actors, type: :binary_id, on_delete: :restrict), null: false
      add :channel, :text, null: false
      add :at, :utc_datetime_usec, null: false
      add :changed_fields, {:array, :text}, null: false
      add :note, :text, null: false
    end

    create constraint(:case_edits, :case_edits_seq_min, check: "(seq >= 2) IS TRUE")

    create constraint(:case_edits, :case_edits_channel_valid,
             check: "(channel IN ('web', 'mcp')) IS TRUE"
           )

    create constraint(:case_edits, :case_edits_changed_fields_nonempty,
             check: "(cardinality(changed_fields) >= 1) IS TRUE"
           )

    create constraint(:case_edits, :case_edits_note_length,
             check:
               "(octet_length(note) > 0 AND octet_length(note) <= 300 AND btrim(note) <> '') IS TRUE"
           )

    create unique_index(:case_edits, [:case_id, "seq DESC"], name: :case_edits_case_id_seq_uidx)

    create table(:case_knowledge_links, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :case_id, references(:cases, type: :binary_id, on_delete: :delete_all), null: false
      add :knowledge_id, references(:facts, type: :binary_id, on_delete: :restrict), null: false
      add :created_at, :utc_datetime_usec, null: false
      add :actor_id, references(:actors, type: :binary_id, on_delete: :restrict), null: false
      add :channel, :text, null: false
    end

    create constraint(:case_knowledge_links, :case_knowledge_links_channel_valid,
             check: "(channel IN ('web', 'mcp')) IS TRUE"
           )

    create unique_index(:case_knowledge_links, [:case_id, :knowledge_id],
             name: :case_knowledge_links_pair_uidx
           )

    create index(:case_knowledge_links, [:knowledge_id, "created_at DESC", "id DESC"],
             name: :case_knowledge_links_by_knowledge_idx
           )

    create index(:case_knowledge_links, [:case_id, "created_at DESC", "id DESC"],
             name: :case_knowledge_links_by_case_idx
           )

    create table(:case_relations, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :from_case_id, references(:cases, type: :binary_id, on_delete: :delete_all), null: false
      add :to_case_id, references(:cases, type: :binary_id, on_delete: :delete_all), null: false
      add :kind, :text, null: false
      add :created_at, :utc_datetime_usec, null: false
      add :actor_id, references(:actors, type: :binary_id, on_delete: :restrict), null: false
      add :channel, :text, null: false
    end

    create constraint(:case_relations, :case_relations_no_self_link,
             check: "(from_case_id <> to_case_id) IS TRUE"
           )

    create constraint(:case_relations, :case_relations_kind_valid,
             check: "(kind IN ('supplements', 'replaces')) IS TRUE"
           )

    create constraint(:case_relations, :case_relations_channel_valid,
             check: "(channel IN ('web', 'mcp')) IS TRUE"
           )

    execute """
    CREATE UNIQUE INDEX case_relations_unordered_pair_uidx
      ON case_relations (LEAST(from_case_id, to_case_id), GREATEST(from_case_id, to_case_id))
    """

    create index(:case_relations, [:from_case_id, "created_at DESC", "id DESC"],
             name: :case_relations_from_idx
           )

    create index(:case_relations, [:to_case_id, "created_at DESC", "id DESC"],
             name: :case_relations_to_idx
           )

    create table(:case_labels, primary_key: false) do
      add :case_id, references(:cases, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :label_id, references(:labels, type: :binary_id, on_delete: :restrict),
        primary_key: true
    end

    create index(:case_labels, [:label_id, :case_id], name: :case_labels_label_id_case_id_index)
  end

  def down do
    execute "SET LOCAL lock_timeout = '5s'"

    execute """
    LOCK TABLE cases, case_edits, case_knowledge_links, case_relations, case_labels
      IN ACCESS EXCLUSIVE MODE
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM cases)
         OR EXISTS (SELECT 1 FROM case_edits)
         OR EXISTS (SELECT 1 FROM case_knowledge_links)
         OR EXISTS (SELECT 1 FROM case_relations)
         OR EXISTS (SELECT 1 FROM case_labels) THEN
        RAISE EXCEPTION 'Refusing to drop non-empty Case tables';
      END IF;
    END $$;
    """

    drop table(:case_labels)
    drop table(:case_relations)
    drop table(:case_knowledge_links)
    drop table(:case_edits)
    drop table(:cases)
  end
end
