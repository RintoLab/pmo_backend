defmodule RintoPMO.Repo.Migrations.DistinguishChatImageUploads do
  use Ecto.Migration

  def change do
    alter table(:attachment_uploads) do
      add :purpose, :string, default: "general", null: false
    end

    create constraint(:attachment_uploads, :attachment_uploads_purpose,
             check: "purpose IN ('general', 'chat_image')"
           )
  end
end
