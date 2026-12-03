defmodule RintoPMO.Knowledge.Habit do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.Skill

  schema "habits" do
    field :body, :string
    field :actor_id, UUIDv7
    field :content_seq, :integer, default: 1
    field :last_confirmed_content_seq, :integer
    field :embedding, Pgvector.Ecto.Vector
    field :embedding_retry_at, :utc_datetime_usec
    field :reference, :string
    field :registered_at, :utc_datetime_usec
    field :registered_via, :map
    field :confirmed_at, :utc_datetime_usec
    field :confirmed_by, UUIDv7
    field :archived_at, :utc_datetime_usec
    field :archived_by, UUIDv7
    field :archived_via, :map

    many_to_many :skills, Skill,
      join_through: "skill_sources",
      join_keys: [habit_id: :id, skill_id: :id]
  end
end
