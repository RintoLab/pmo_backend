# Historical fixtures use SQL only for schema deliberately absent from the application.
import RintoPMO.Factory
alias RintoPMO.Repo
:ok = Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
doc = insert(:document, project: insert(:project, slug: "historical-upgrade-fixture"))
rev = insert(:document_revision, document: doc)
block = insert(:document_block, revision: rev, content: "Original")

proposal =
  insert(:block_proposal,
    document: doc,
    base_revision: rev,
    block_id: block.block_id,
    content: "Historical candidate",
    staged: true
  )

insert(:block_proposal,
  document: doc,
  base_revision: rev,
  block_id: block.block_id,
  content: "Rejected alternative",
  status: :rejected,
  decided_reason: "Human review",
  decided_at: DateTime.utc_now(),
  decided_by_actor_id: block.actor_id
)

topic = UUIDv7.generate()
message = UUIDv7.generate()

Repo.query!(
  "INSERT INTO conversations (id, inserted_at, updated_at) VALUES ($1::text::uuid, now(), now())",
  [topic]
)

Repo.query!(
  "INSERT INTO messages (id,conversation_id,role,content,position,inserted_at,updated_at) VALUES ($1::text::uuid,$2::text::uuid,'assistant','old message',0,now(),now())",
  [message, topic]
)

Repo.query!(
  "INSERT INTO message_refs (id,message_id,ref_type,position,payload,inserted_at,updated_at) VALUES (gen_random_uuid(),$1::text::uuid,'document',0,'{}',now(),now())",
  [message]
)

Repo.query!(
  "UPDATE document_revisions SET source_conversation_id=$1::text::uuid WHERE id=$2::text::uuid",
  [topic, rev.id]
)

Repo.query!("UPDATE block_proposals SET conversation_id=$1::text::uuid WHERE id=$2::text::uuid", [
  topic,
  proposal.id
])

for {source, sid, target, tid} <- [
      {"message", message, "document", doc.id},
      {"document_block", block.block_id, "conversation", topic},
      {"document_block", block.block_id, "proposal", proposal.id}
    ] do
  Repo.insert!(%RintoPMO.Links.Link{
    source_type: source,
    source_id: sid,
    target_type: target,
    target_id: tid,
    label: "sample",
    position: 0
  })
end
