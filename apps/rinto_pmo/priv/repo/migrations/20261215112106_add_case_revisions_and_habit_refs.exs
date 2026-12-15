defmodule RintoPMO.Repo.Migrations.AddCaseRevisionsAndHabitRefs do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '5s'"

    execute """
    CREATE TABLE cases (
      id uuid PRIMARY KEY,
      current_revision_id uuid NOT NULL,
      registered_by_id uuid NOT NULL REFERENCES actors(id),
      registered_by jsonb NOT NULL,
      registered_at timestamptz NOT NULL,
      registered_via text NOT NULL,
      updated_at timestamptz NOT NULL
    )
    """

    create index(:cases, [:updated_at, :id])

    execute """
    CREATE TABLE case_revisions (
      id uuid PRIMARY KEY,
      case_id uuid NOT NULL REFERENCES cases(id),
      version bigint NOT NULL CHECK (version BETWEEN 1 AND 9007199254740991),
      previous_revision_id uuid,
      change_note text,
      authored_by_id uuid NOT NULL REFERENCES actors(id),
      authored_by jsonb NOT NULL,
      authored_at timestamptz NOT NULL,
      authored_via text NOT NULL,
      snapshot jsonb NOT NULL,
      UNIQUE (case_id, id),
      UNIQUE (case_id, version),
      FOREIGN KEY (case_id, previous_revision_id) REFERENCES case_revisions(case_id, id),
      CHECK ((version = 1 AND previous_revision_id IS NULL AND change_note IS NULL)
         OR (version > 1 AND previous_revision_id IS NOT NULL AND previous_revision_id <> id
             AND change_note IS NOT NULL AND btrim(change_note) <> '' AND octet_length(change_note) <= 1024))
    )
    """

    execute """
    ALTER TABLE cases ADD CONSTRAINT cases_current_revision
      FOREIGN KEY (id, current_revision_id) REFERENCES case_revisions(case_id, id)
      DEFERRABLE INITIALLY DEFERRED
    """

    execute """
    CREATE TABLE case_revision_labels (
      revision_id uuid NOT NULL REFERENCES case_revisions(id),
      label_id uuid NOT NULL REFERENCES labels(id),
      property_id uuid NOT NULL,
      name text NOT NULL,
      value text NOT NULL,
      PRIMARY KEY (revision_id, label_id)
    )
    """

    create index(:case_revision_labels, [:label_id, :revision_id])

    execute """
    CREATE TABLE habit_revision_cases (
      target_type text GENERATED ALWAYS AS ('habit'::text) STORED,
      habit_id uuid NOT NULL,
      habit_revision_id uuid NOT NULL,
      case_id uuid NOT NULL,
      case_revision_id uuid NOT NULL,
      change_kind text NOT NULL CHECK (change_kind IN ('condition','preference','both','unclear','initial')),
      effect text CHECK (effect IN ('support','exception','narrow','expand','overturn')),
      impact_note text NOT NULL CHECK (btrim(impact_note) <> '' AND octet_length(impact_note) <= 1024),
      PRIMARY KEY (habit_revision_id, case_id),
      FOREIGN KEY (target_type, habit_id) REFERENCES facts(type, id),
      FOREIGN KEY (habit_id, habit_revision_id) REFERENCES fact_revisions(fact_id, id),
      FOREIGN KEY (case_id, case_revision_id) REFERENCES case_revisions(case_id, id)
    )
    """

    create index(:habit_revision_cases, [:case_id, :case_revision_id, :habit_revision_id])
    create index(:habit_revision_cases, [:case_id, :habit_revision_id])
  end

  # Even an explicit empty collection can leave a successful request without
  # an edge. Never infer downgrade safety from empty tables alone.
  def down do
    execute "LOCK TABLE cases, case_revisions, case_revision_labels, habit_revision_cases, knowledge_requests IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT FROM cases) OR EXISTS (SELECT FROM case_revisions)
        OR EXISTS (SELECT FROM case_revision_labels) OR EXISTS (SELECT FROM habit_revision_cases)
        OR EXISTS (SELECT FROM knowledge_requests WHERE operation IN
          ('case_register','case_revise','habit_register','habit_propose_correction'))
      THEN RAISE EXCEPTION 'Cannot prove a lossless Case downgrade; keep the schema';
      END IF;
    END $$
    """

    drop table(:habit_revision_cases)
    drop table(:case_revision_labels)
    execute "ALTER TABLE cases DROP CONSTRAINT cases_current_revision"
    drop table(:case_revisions)
    drop table(:cases)
  end
end
