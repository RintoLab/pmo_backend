defmodule RintoPMO.Repo.Migrations.AddRequirementPlannedStartOn do
  use Ecto.Migration

  def change do
    alter table(:requirements) do
      add :planned_start_on, :date
    end

    create index(:requirements, [:planned_start_on, :project_id],
             where: "planned_start_on IS NOT NULL"
           )
  end
end
