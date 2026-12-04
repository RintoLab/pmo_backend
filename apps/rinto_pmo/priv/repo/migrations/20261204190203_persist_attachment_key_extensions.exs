defmodule RintoPMO.Repo.Migrations.PersistAttachmentKeyExtensions do
  use Ecto.Migration

  def change do
    # Null retains the historical UUID-only URI and S3 key without rewriting any object.
    alter table(:attachment_uploads) do
      add :extension, :string
    end

    alter table(:attachments) do
      add :extension, :string
    end
  end
end
