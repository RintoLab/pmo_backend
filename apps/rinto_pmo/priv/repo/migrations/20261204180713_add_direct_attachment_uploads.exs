defmodule RintoPMO.Repo.Migrations.AddDirectAttachmentUploads do
  use Ecto.Migration

  def change do
    create table(:attachment_uploads, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :actor_id, references(:actors, type: :binary_id), null: false
      add :filename, :string
      add :content_type, :string, null: false
      add :bind_expires_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:attachment_uploads, [:bind_expires_at, :id])
    create index(:attachment_uploads, [:actor_id])

    alter table(:attachments) do
      modify :width, :integer, null: true, from: {:integer, null: false}
      modify :height, :integer, null: true, from: {:integer, null: false}
      modify :checksum, :string, null: true, from: {:string, null: false}
    end

    create constraint(:attachments, :attachments_image_metadata,
             check: """
             (width IS NOT NULL AND height IS NOT NULL AND checksum IS NOT NULL)
             OR (width IS NULL AND height IS NULL AND checksum IS NULL)
             """
           )
  end
end
