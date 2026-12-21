defmodule RintoPMO.Attachments.DedicatedScopeTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.{Attachment, ChatImages, Key, Lifecycle}
  alias RintoPMO.References.Resolver

  test "ordinary attachment consumers treat a dedicated row as missing" do
    actor = insert(:actor)
    attachment = insert(:attachment, actor: actor, extension: "png", is_dedicated: true)
    key = Key.from_record(attachment)
    uri = "rinto://attachment/#{key}"
    text = "![synthetic](#{uri})"

    for id_or_key <- [attachment.id, key] do
      assert_raise Ecto.NoResultsError, fn -> Attachments.get_attachment!(id_or_key) end
    end

    assert {:error, :not_found} = Attachments.read_attachment(attachment)
    assert {:error, :not_found} = Attachments.delete_attachment(attachment)
    assert {:error, :not_found} = Attachments.download_url(attachment)
    assert {:error, :not_found} = Attachments.download_url(uri)
    assert {:ok, [%{state: :broken}]} = Resolver.resolve([uri])
    assert {:error, :image_not_ready} = ChatImages.bind_for_send(actor.id, text)

    for bind <- [
          fn -> Attachments.bind_references(Repo, [text]) end,
          fn -> Lifecycle.bind_resolution_references(Repo, [text], actor.id, nil) end
        ] do
      assert {:error, {:unresolvable_references, %{reason: :attachment_not_found, uris: [^uri]}}} =
               Repo.transact(bind)
    end

    assert Repo.get!(Attachment, attachment.id).is_dedicated
  end

  test "scope is assigned on insert and is not writable even through an unscoped SQL update" do
    sql = "UPDATE attachments SET is_dedicated = $2 WHERE id = $1"

    for dedicated? <- [true, false] do
      attachment = insert(:attachment, is_dedicated: dedicated?)
      id = Ecto.UUID.dump!(attachment.id)

      assert {:error, %Postgrex.Error{postgres: %{constraint: "attachments_scope_immutable"}}} =
               Repo.query(sql, [id, not dedicated?], mode: :savepoint)

      assert Repo.get!(Attachment, attachment.id).is_dedicated == dedicated?
    end
  end
end
