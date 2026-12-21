defmodule RintoPMO.PendingResolutionFixture do
  @moduledoc false

  alias RintoPMO.Documents.{DocumentRevision, NativeDocuments, NativeProposals, Publication}
  alias RintoPMO.Repo

  def seed(owner, author, pending_text \\ "期限 14 天\n", deleter \\ nil) do
    deleter = deleter || owner

    {:ok, doc} =
      NativeDocuments.create(owner, %{
        "scope" => "native",
        "title" => "Retain",
        "markdown" => "# A\n\n# X\n"
      })

    {:ok, doc} = lock(doc, owner, true)
    target = List.last(doc.latest_revision.blocks).block_id

    op =
      if is_function(pending_text, 1),
        do: pending_text.(target),
        else: %{"op" => "update", "block_id" => target, "content" => pending_text}

    {:ok, %{working_copy: source}} = save(doc, author, %{"block_ops" => [op]})

    {:ok, _} = save(doc, deleter, %{"block_ops" => [%{"op" => "delete", "block_id" => target}]})
    {:ok, %{proposals: proposals}} = NativeProposals.review(doc.id, owner)
    delete = Enum.find(proposals, &(&1["operation"] == "delete"))

    {revision, published} = publish_one(doc, owner, delete["id"])
    [%{pending: [item]} = blocker] = published.remaining

    %{
      doc: %{doc | latest_revision: revision},
      original: doc.latest_revision,
      p: item["id"],
      item: item,
      target: target,
      blocker: blocker,
      owner: owner,
      author: author,
      source: source
    }
  end

  def publish_one(doc, owner, proposal_id) do
    entry =
      Map.merge(scope(doc), %{
        "document_id" => doc.id,
        "expected_mode" => "manual",
        "proposal_ids" => [proposal_id]
      })

    {:ok, preview} = Publication.preview(owner, %{"commits" => [entry]})
    [view] = preview.previews

    {:ok, %{publications: [published]}} =
      Publication.publish(owner, %{
        "commits" => [Map.put(entry, "expected_selection", view.expected_selection)],
        "preview_match" => preview.preview_match
      })

    {read_head(published.current_revision_id), published}
  end

  def scope(doc),
    do: %{
      "scope" => "native",
      "scope_binding_id" => doc.scope_binding_id,
      "base_revision_id" => doc.latest_revision.id
    }

  def lock(doc, owner, value),
    do:
      NativeDocuments.update_lock(
        doc.id,
        owner,
        Map.merge(scope(doc), %{"expected_locked" => not value, "locked" => value})
      )

  def save(doc, actor, attrs),
    do:
      NativeDocuments.update_content(
        doc.id,
        actor,
        Map.merge(scope(doc), %{
          "intent" => "proposal_only",
          "expected_mode" => "manual",
          "working_copy_id" => nil,
          "working_copy_version" => 0
        })
        |> Map.merge(attrs)
      )

  def read_head(id), do: Repo.get!(DocumentRevision, id) |> Repo.preload(:blocks)

  def command(c, decision, resolution \\ nil) do
    input =
      Map.merge(scope(c.doc), %{
        "action" => "preview",
        "decision" => decision,
        "expected_mode" => "manual",
        "working_copy_id" => c.blocker.working_copy_id,
        "working_copy_version" => c.blocker.working_copy_version,
        "expected_source_actor_id" => c.author.id
      })

    if resolution, do: Map.put(input, "resolution", resolution), else: input
  end

  def confirm(input, preview),
    do: Map.merge(input, %{"action" => "confirm", "preview_match" => preview.preview_match})

  def insert(text),
    do: %{
      "operation" => "insert_block",
      "after_block_id" => nil,
      "client_ref" => "replacement",
      "content" => text
    }
end
