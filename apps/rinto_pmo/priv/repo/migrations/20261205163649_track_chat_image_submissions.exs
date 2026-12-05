defmodule RintoPMO.Repo.Migrations.TrackChatImageSubmissions do
  use Ecto.Migration

  def change do
    create table(:chat_image_submissions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :session_id, :binary_id, null: false
      add :actor_id, references(:actors, type: :binary_id), null: false
      add :content_hash, :binary, null: false
      add :image_ids, {:array, :binary_id}, null: false
      add :state, :string, null: false
      add :receipt, :map
      add :error, :string

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:chat_image_submissions, :chat_image_submissions_state,
             check: """
             (state = 'pending' AND receipt IS NULL AND error IS NULL) OR
             (state IN ('accepted', 'bound') AND receipt IS NOT NULL AND error IS NULL) OR
             (state = 'rejected' AND receipt IS NULL AND error IS NOT NULL)
             """
           )

    alter table(:attachment_uploads) do
      add :chat_submission_id, references(:chat_image_submissions, type: :binary_id)
      add :chat_snapshot, :map
      add :chat_bound, :boolean, null: false, default: false
    end

    create index(:attachment_uploads, [:chat_submission_id])

    create constraint(:attachment_uploads, :attachment_uploads_chat_reservation,
             check: """
             (chat_submission_id IS NULL AND chat_snapshot IS NULL AND NOT chat_bound) OR
             (purpose = 'chat_image' AND chat_submission_id IS NOT NULL AND chat_snapshot IS NOT NULL)
             """
           )
  end
end
