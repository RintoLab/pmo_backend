defmodule RintoPMO.Attachments.DedicatedRebindTest do
  use RintoPMO.DataCase, async: true

  import Ecto.Query

  alias RintoPMO.Annotations.{Annotation, AnnotationReply}
  alias RintoPMO.Attachments.{Dedicated, Key}
  alias RintoPMO.Documents.{Document, DocumentRevision}

  setup do
    actor = insert(:actor)

    doc =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    rev = Repo.insert!(%DocumentRevision{document_id: doc.id, creator_id: actor.id})

    ann =
      Repo.insert!(%Annotation{
        document_id: doc.id,
        revision_id: rev.id,
        actor_id: actor.id,
        content: "initial"
      })

    reply =
      Repo.insert!(%AnnotationReply{
        annotation_id: ann.id,
        actor_id: actor.id,
        position: 0,
        content: "reply"
      })

    a1 = insert(:attachment, actor: actor, extension: "png", is_dedicated: true)
    a2 = insert(:attachment, actor: actor, extension: "png", is_dedicated: true)
    a3 = insert(:attachment, actor: actor, extension: "png", is_dedicated: true)
    r1 = insert(:attachment, actor: actor, extension: "png", is_dedicated: true)

    # Seed origin rows at revision level so dedicated resolution accepts them
    for att <- [a1, a2, a3, r1] do
      Repo.insert_all("dedicated_attachment_references", [
        %{
          id: Ecto.UUID.dump!(UUIDv7.generate()),
          attachment_id: Ecto.UUID.dump!(att.id),
          document_id: Ecto.UUID.dump!(doc.id),
          revision_id: Ecto.UUID.dump!(rev.id),
          annotation_id: nil,
          reply_id: nil
        }
      ])
    end

    %{
      actor: actor,
      doc: doc,
      rev: rev,
      ann: ann,
      reply: reply,
      a1: a1,
      a2: a2,
      a3: a3,
      r1: r1
    }
  end

  test "rebind keeps existing, adds new, prunes removed, and preserves reply rows when reply_id is nil",
       c do
    ann_loc = %{
      document_id: c.doc.id,
      revision_id: c.rev.id,
      annotation_id: c.ann.id,
      reply_id: nil
    }

    reply_loc = %{ann_loc | reply_id: c.reply.id}

    k1 = Key.from_record(c.a1)
    k2 = Key.from_record(c.a2)
    k3 = Key.from_record(c.a3)
    kr1 = Key.from_record(c.r1)

    {:ok, :ok} =
      Repo.transact(fn repo ->
        with :ok <-
               Dedicated.bind(
                 repo,
                 ann_loc,
                 ["keep rinto://attachment/#{k1} drop rinto://attachment/#{k3}"],
                 c.actor.id,
                 fn _ -> true end
               ),
             :ok <-
               Dedicated.bind(
                 repo,
                 reply_loc,
                 ["reply rinto://attachment/#{kr1}"],
                 c.actor.id,
                 fn _ -> true end
               ) do
          {:ok, :ok}
        end
      end)

    # Rebind annotation: keep k1, add k2, remove k3; reply's kr1 MUST remain untouched
    {:ok, :ok} =
      Repo.transact(fn repo ->
        with :ok <-
               Dedicated.rebind(
                 repo,
                 ann_loc,
                 ["still rinto://attachment/#{k1} and new rinto://attachment/#{k2}"],
                 c.actor.id,
                 fn _ -> true end
               ) do
          {:ok, :ok}
        end
      end)

    assert {:ok, _} = Dedicated.locate(Repo, ann_loc, k1)
    assert {:ok, _} = Dedicated.locate(Repo, ann_loc, k2)
    assert {:error, :not_found} = Dedicated.locate(Repo, ann_loc, k3)
    assert {:ok, _} = Dedicated.locate(Repo, reply_loc, kr1)

    # Rebind annotation with empty attachment references (new_ids == []):
    # deletes all annotation-level rows, still preserves reply-level rows
    {:ok, :ok} =
      Repo.transact(fn repo ->
        with :ok <-
               Dedicated.rebind(repo, ann_loc, ["no attachments left"], c.actor.id, fn _ ->
                 true
               end) do
          {:ok, :ok}
        end
      end)

    assert {:error, :not_found} = Dedicated.locate(Repo, ann_loc, k1)
    assert {:error, :not_found} = Dedicated.locate(Repo, ann_loc, k2)
    assert {:ok, _} = Dedicated.locate(Repo, reply_loc, kr1)
  end

  test "delete_location cleans reply 4-tuple or full annotation 3-tuple so FK RESTRICT deletion succeeds",
       c do
    ann_loc = %{
      document_id: c.doc.id,
      revision_id: c.rev.id,
      annotation_id: c.ann.id,
      reply_id: nil
    }

    reply_loc = %{ann_loc | reply_id: c.reply.id}
    k1 = Key.from_record(c.a1)
    kr1 = Key.from_record(c.r1)

    {:ok, :ok} =
      Repo.transact(fn repo ->
        with :ok <-
               Dedicated.bind(repo, ann_loc, ["rinto://attachment/#{k1}"], c.actor.id, fn _ ->
                 true
               end),
             :ok <-
               Dedicated.bind(repo, reply_loc, ["rinto://attachment/#{kr1}"], c.actor.id, fn _ ->
                 true
               end) do
          {:ok, :ok}
        end
      end)

    # Delete annotation-level + reply-level rows via 3-tuple and delete annotation
    {:ok, :deleted} =
      Repo.transact(fn repo ->
        :ok = Dedicated.delete_location(repo, ann_loc)
        {:ok, _} = repo.delete(c.ann)
        {:ok, :deleted}
      end)

    assert 0 ==
             Repo.aggregate(
               from(x in "dedicated_attachment_references",
                 where:
                   x.document_id == type(^c.doc.id, UUIDv7) and
                     not is_nil(x.annotation_id)
               ),
               :count
             )
  end
end
