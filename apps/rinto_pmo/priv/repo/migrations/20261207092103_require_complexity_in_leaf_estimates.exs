defmodule RintoPMO.Repo.Migrations.RequireComplexityInLeafEstimates do
  use Ecto.Migration

  def change do
    alter table(:requirements) do
      add :estimate_complexity, :integer
    end

    # The existing estimate check guarantees O/L/P/D are either all NULL or
    # all present. Require C in the same group, without backfilling a rating.
    # This validated constraint will reject a cutover with legacy estimates.
    create constraint(:requirements, :requirements_estimate_complexity_check,
             check: """
             (estimate_optimistic IS NULL AND estimate_complexity IS NULL)
             OR (
               estimate_optimistic IS NOT NULL
               AND estimate_complexity IS NOT NULL
               AND estimate_complexity BETWEEN 1 AND 5
             )
             """
           )
  end
end
