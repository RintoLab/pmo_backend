defmodule RintoPMO.Repo.Migrations.UnifyHabitRevisions do
  use Ecto.Migration

  def up do
    execute "LOCK TABLE facts, fact_revisions, habits, skill_sources, habit_labels, fact_labels IN ACCESS EXCLUSIVE MODE"

    # This cutover assumes the old Habit store is empty. Never infer that
    # assumption from an environment name, or drop data if it is wrong.
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM habits) THEN
        RAISE EXCEPTION 'Cannot unify Habit revisions: the old habits table is not empty';
      END IF;
    END $$
    """

    alter table(:facts) do
      add :type, :text, null: false, default: "fact"
      add :habit_reference, :text
      add :habit_content_seq, :bigint
    end

    create constraint(:facts, :facts_type, check: "type IN ('fact', 'habit')")
    create unique_index(:facts, [:type, :id])

    alter table(:fact_revisions) do
      add :habit_content_seq, :bigint
    end

    create unique_index(:fact_revisions, [:fact_id, :habit_content_seq],
             where: "habit_content_seq IS NOT NULL"
           )

    for {table, key, type, delete} <- [
          {:skill_sources, :habit_id, :habit, ""},
          {:habit_labels, :habit_id, :habit, "ON DELETE CASCADE"},
          {:fact_labels, :fact_id, :fact, "ON DELETE CASCADE"}
        ] do
      execute """
      ALTER TABLE #{table}
        DROP CONSTRAINT #{table}_#{key}_fkey,
        ADD COLUMN target_type text GENERATED ALWAYS AS ('#{type}'::text) STORED,
        ADD CONSTRAINT #{table}_typed_target_fkey
          FOREIGN KEY (target_type, #{key}) REFERENCES facts (type, id) #{delete}
      """
    end

    drop table(:habits)
  end

  def down do
    raise Ecto.MigrationError,
          "Habit revisions cannot be downgraded losslessly; restore a pre-migration backup"
  end
end
