defmodule RintoPMO.Attachments.LifecycleTest do
  use RintoPMO.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.{Attachment, CleanupWorker, Dedicated, Key, Storage, Upload}
  alias RintoPMO.Documents
  alias RintoPMO.Documents.{Document, DocumentRevision}
  alias RintoPMO.Knowledge.Facts
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Links
  alias RintoPMO.References
  alias RintoPMO.References.Resolver
  alias RintoPMO.Reviews

  @pdf "%PDF-1.7 example"

  setup do
    previous = Application.get_env(:rinto_pmo, :attachment_direct_upload)
    Application.put_env(:rinto_pmo, :attachment_direct_upload, RintoPMO.DirectUploadFixture)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:rinto_pmo, :attachment_direct_upload, previous),
        else: Application.delete_env(:rinto_pmo, :attachment_direct_upload)
    end)

    objects = start_supervised!({Agent, fn -> %{} end})
    Req.Test.stub(Storage, &object_request(&1, objects))
    %{objects: objects}
  end

  test "registers before exposing a staging grant from a capable storage implementation" do
    actor = insert(:actor)
    type = ~s(text/plain; charset="utf-8")

    assert {:ok, application} =
             Attachments.prepare_upload(%{
               actor_id: actor.id,
               content_type: type,
               filename: "notes.txt"
             })

    %{res_key: key, uri: uri, upload: grant} = application
    id = Key.id(key)
    assert key == id <> ".txt"
    assert uri == "rinto://attachment/#{key}"

    assert %Upload{actor_id: actor_id, content_type: ^type, filename: "notes.txt"} =
             Repo.get!(Upload, id)

    assert actor_id == actor.id
    assert Repo.get!(Upload, id).bind_expires_at == application.bind_expires_at
    refute Repo.get(Attachment, id)
    assert {:error, :not_found} = Attachments.download_url(uri)
    assert Repo.get(Upload, id)
    assert DateTime.before?(application.upload_expires_at, application.bind_expires_at)

    assert %{method: "POST", url: "https://fixture.example.test/", fields: fields} = grant
    assert fields["key"] == "attachment-uploads/#{key}"
    assert fields["Content-Type"] == type
  end

  test "chooses the key suffix from MIME, not the filename, and rejects key aliases", %{
    objects: objects
  } do
    actor = insert(:actor)

    assert {:ok, upload} =
             Attachments.prepare_upload(%{
               actor_id: actor.id,
               content_type: "application/pdf",
               filename: "photo.png"
             })

    assert {:ok, {id, "pdf"}} = Key.parse(upload.res_key)
    assert Repo.get!(Upload, id).filename == "photo.png"

    bare = "rinto://attachment/#{id}"
    wrong = bare <> ".png"
    stage(objects, upload)

    assert {:error, :unresolvable_references, %{reason: :attachment_not_found, uris: [^wrong]}} =
             create_document(actor, "[file](#{wrong})")

    assert {:ok, _document} = create_document(actor, "[file](#{upload.uri})")
    assert {:ok, _, 300} = Attachments.download_url(upload.uri)
    assert %Attachment{id: ^id} = Attachments.get_attachment!(upload.res_key)
    assert %Attachment{id: ^id} = Attachments.get_attachment!(id)
    assert_raise Ecto.NoResultsError, fn -> Attachments.get_attachment!(id <> ".png") end
    assert {:error, :not_found} = Attachments.download_url(bare)
    assert {:error, :not_found} = Attachments.download_url(wrong)
    assert :ok = Resolver.validate("[file](#{upload.uri})")
    assert {:error, [^wrong]} = Resolver.validate("[file](#{wrong})")
  end

  test "persists keys exactly as mapped, or as a bare UUID when MIME has no mapping", %{
    objects: objects
  } do
    actor = insert(:actor)

    for {type, extension} <- [
          {"application/vnd.api+json", "json-api"},
          {"application/json-patch+json", "json-patch"},
          {"application/octet-stream", "bin"},
          {"application/x-rinto-unknown", nil}
        ] do
      upload = application(actor, type)
      id = Key.id(upload.res_key)
      expected_key = if extension, do: id <> "." <> extension, else: id
      assert upload.res_key == expected_key
      assert upload.uri == "rinto://attachment/#{expected_key}"
      assert upload.upload.fields["key"] == "attachment-uploads/#{expected_key}"
      assert %Upload{extension: ^extension} = Repo.get!(Upload, id)

      stage(objects, upload, "file", type)

      assert {:ok, _document} = create_document(actor, "[file](#{upload.uri})")
      assert %Attachment{extension: ^extension} = Repo.get!(Attachment, id)
      assert {:ok, signed_get, 300} = Attachments.download_url(upload.uri)
      assert URI.parse(signed_get).path == "/test-bucket/attachments/#{expected_key}"
      assert %Attachment{id: ^id} = Attachments.get_attachment!(expected_key)
    end
  end

  test "rejects invalid MIME parameters and invalid actors without creating applications" do
    actor = insert(:actor)

    for type <- [
          "text",
          "image/png; option",
          "text/plain; foo=bar\r\nx: evil",
          "text/plain; t=\"unterminated"
        ] do
      assert {:error, changeset} =
               Attachments.prepare_upload(%{actor_id: actor.id, content_type: type})

      assert %{content_type: [_ | _]} = errors_on(changeset)
    end

    assert {:error, :bad_request, _} =
             Attachments.prepare_upload(%{content_type: "application/octet-stream"})

    assert {:error, fields} =
             Attachments.prepare_upload(%{
               actor_id: UUIDv7.generate(),
               content_type: "application/pdf"
             })

    assert %{actor_id: [_ | _]} = errors_on(fields)
    assert Repo.aggregate(Upload, :count) == 0
  end

  test "binds links and image nodes, preserves the old revision, and isolates old upload writes",
       %{objects: objects} do
    actor = insert(:actor)
    link = application(actor)
    image = application(actor, "image/svg+xml")
    stage(objects, link)
    stage(objects, image, "<svg/>", "image/svg+xml")

    markdown = "[file](#{link.uri})\n\n![image](#{image.uri})"
    assert {:ok, doc} = create_document(actor, markdown)
    assert Repo.get!(Attachment, Key.id(link.res_key)).byte_size == byte_size(@pdf)

    assert %Attachment{width: nil, height: nil, checksum: nil} =
             Repo.get!(Attachment, Key.id(image.res_key))

    refute Repo.get(Upload, Key.id(link.res_key))
    refute Repo.get(Upload, Key.id(image.res_key))

    # A still-valid (or delayed) POST can only replace the staging object.
    stage(objects, link, "changed")
    assert {:ok, @pdf} = Attachments.read_attachment(Repo.get!(Attachment, Key.id(link.res_key)))
    assert {:ok, url, 300} = Attachments.download_url(image.uri)
    params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert params["response-content-disposition"] == "attachment"
    assert params["response-content-type"] == "application/octet-stream"
    assert params["X-Amz-Expires"] == "300"
    assert {:error, :bad_request, _} = Attachments.download_url("rinto://document/#{doc.id}")

    assert {:ok, _another} = create_document(actor, "[same file](#{link.uri})")
    {:ok, image_reference} = References.parse(image.uri)
    assert [_] = Links.backlinks(image_reference)
    [_title, %{block_id: block_id}] = doc.latest_revision.blocks

    assert {:ok, _revision} =
             Documents.create_revision(doc, %{
               actor_id: actor.id,
               base_revision_id: doc.latest_revision.id,
               block_ops: [
                 %{op: "update", actor_id: actor.id, block_id: block_id, content: "new text"}
               ]
             })

    old = Documents.get_revision!(doc, doc.latest_revision.id)
    assert [%{role: :title}, %{role: :body, content: old_markdown}] = old.blocks
    assert old_markdown =~ image.uri
    assert Links.backlinks(image_reference) == []
    assert :ok = Attachments.cleanup_expired(DateTime.add(image.bind_expires_at, 1))
    assert {:ok, _, 300} = Attachments.download_url(image.uri)

    assert {:ok, "<svg/>"} =
             Attachments.read_attachment(Repo.get!(Attachment, Key.id(image.res_key)))
  end

  test "refuses missing or wrong objects; preview and failures never publish", %{
    objects: objects
  } do
    actor = insert(:actor)
    upload = application(actor)
    markdown = "![image](#{upload.uri})"

    assert {:ok, [_]} = Documents.preview_blocks(markdown)

    assert {:error, :unresolvable_references, %{reason: :object_missing}} =
             create_document(actor, markdown)

    stage(objects, upload, @pdf, "image/jpeg")

    assert {:error, :unresolvable_references, %{reason: :content_type_mismatch}} =
             create_document(actor, markdown)

    stage(objects, upload)
    Req.Test.expect(Storage, &object_request(&1, objects))

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "PUT"
      Plug.Conn.send_resp(conn, 200, "<Error><Code>InternalError</Code></Error>")
    end)

    assert {:error, :unresolvable_references, %{reason: :storage_failed}} =
             create_document(actor, markdown)

    assert {:error, :validation_error, %{title: ["can't be blank"]}} =
             create_document(actor, markdown, "")

    assert Repo.aggregate(from(d in Document, where: d.is_native), :count) == 0
    assert Repo.get(Upload, Key.id(upload.res_key))
    refute Repo.get(Attachment, Key.id(upload.res_key))
    assert {:error, :not_found} = Attachments.download_url(upload.uri)

    put_object(objects, "attachments", upload.res_key, @pdf, "application/octet-stream")
    Agent.update(objects, &put_in(&1, [{"attachments", upload.res_key}, :source_marker], "other"))
    stage(objects, upload, "another file")

    assert {:error, :unresolvable_references, %{reason: :object_changed}} =
             create_document(actor, markdown)

    Agent.update(objects, &Map.delete(&1, {"attachments", upload.res_key}))
    stage(objects, upload)
    assert {:ok, _doc} = create_document(actor, markdown)
  end

  test "Fact saves bind dedicated uploads and isolate them from shared attachment downloads", %{
    objects: objects
  } do
    actor = insert(:multica_agent)
    audit = %{actor_id: actor.id, channel: "mcp"}
    [registration, correction, research] = for _ <- 1..3, do: application(actor)
    for upload <- [registration, correction, research], do: stage(objects, upload)

    statement = "Read [the original](#{registration.uri})."

    assert {:ok, %{"fact_id" => fact, "pending_revision_id" => base}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "Topic", statement: statement, request_id: "register"},
               audit
             )

    assert Repo.get!(Attachment, Key.id(registration.res_key)).is_dedicated == true
    assert {:error, :not_found} = Attachments.download_url(registration.uri)

    assert {:ok, _} =
             Facts.confirm(
               %{id: fact, revision_id: base, expected_current_revision_id: nil},
               audit
             )

    assert {:ok, %{"revision_id" => candidate}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{
                 id: fact,
                 base_revision_id: base,
                 applies_to: "[Scope](#{correction.uri})",
                 request_id: "correction"
               },
               audit
             )

    assert Repo.get!(Attachment, Key.id(correction.res_key)).is_dedicated == true

    assert {:ok, %{"exploration_request_id" => request}} =
             Facts.request_exploration(
               %{
                 id: fact,
                 revision_id: candidate,
                 request_id: "investigate",
                 question: "What supports this?"
               },
               audit
             )

    evidence = "[New evidence](#{research.uri})"

    assert {:ok, %{"revision_id" => followup}} =
             LegacyKnowledgeFixture.complete_exploration(
               Facts,
               %{exploration_request_id: request, evidence: evidence},
               audit
             )

    assert Repo.get!(Attachment, Key.id(research.res_key)).is_dedicated == true

    assert {:ok,
            [
              %{
                revision_id: ^followup,
                current_revision_id: ^base,
                reviewable: true
              }
            ]} = Facts.list_candidates()
  end

  test "a document edit may keep or remove a dangling legacy attachment, but cannot reintroduce it" do
    actor = insert(:actor)
    old = insert(:attachment)
    old_uri = "rinto://attachment/#{old.id}"
    markdown = "![old image](#{old_uri})"
    assert {:ok, doc} = create_document(actor, markdown)
    Repo.delete!(old)

    assert {:ok, retained} = revise(doc, doc.latest_revision, actor, "fixed typo\n\n" <> markdown)
    assert {:ok, removed} = revise(doc, retained, actor, "removed the old link")

    assert {:error, :unresolvable_references, %{reason: :attachment_not_found, uris: [^old_uri]}} =
             revise(doc, removed, actor, markdown)
  end

  test "dedicated draft edit enforces attachment availability via Dedicated.bind" do
    human = insert(:human_profile)
    caller = {:web, human.id, RintoPMO.Actors.actor_token_generation()}
    attachment = insert(:attachment)
    {:ok, review} = Reviews.create_review(%{title: "drafts"})
    markdown = "[old file](rinto://attachment/#{attachment.id})"

    {:ok, draft} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{title: "first", markdown: markdown})

    Repo.delete!(attachment)

    assert {:error, :validation_error, %{attachments: _}} =
             RintoPMO.Reviews.DraftBook.update(caller, review.id, draft.id, %{
               markdown: markdown <> " — corrected",
               base_version: draft.version
             })

    assert {:error, :unresolvable_references, _details} =
             RintoPMO.LegacyDraftFixture.create(review.id, %{
               title: "new draft",
               markdown: markdown
             })
  end

  test "draft book snapshot and rejected stale save follow the same binding boundary", %{
    objects: objects
  } do
    actor = insert(:human_profile)
    caller = {:web, actor.id, RintoPMO.Actors.actor_token_generation()}
    upload = application(actor)
    stage(objects, upload)
    {:ok, review} = Reviews.create_review(%{title: "drafts"})

    {:ok, draft} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{title: "first", markdown: "draft"})

    markdown = "[file](#{upload.uri})"

    assert {:error, :stale_review_document} =
             RintoPMO.Reviews.DraftBook.update(caller, review.id, draft.id, %{
               markdown: markdown,
               base_version: draft.version + 1
             })

    refute Repo.get(Attachment, Key.id(upload.res_key))

    assert {:ok, updated} =
             RintoPMO.Reviews.DraftBook.update(caller, review.id, draft.id, %{
               markdown: markdown,
               base_version: draft.version
             })

    assert Repo.get!(Attachment, Key.id(upload.res_key)).filename == "example"
    assert updated.markdown == markdown
    revisions = Reviews.list_revisions(review.id, draft.id)
    assert length(revisions) == 2
  end

  test "daily worker rejects expired saves, removes only expired applications and retries S3 failure",
       %{objects: objects} do
    actor = insert(:actor)
    empty = application(actor)
    uploaded = application(actor)
    fresh = application(actor)
    bound = application(actor)
    stage(objects, uploaded)
    stage(objects, fresh)
    stage(objects, bound)
    assert {:ok, _} = create_document(actor, "[bound](#{bound.uri})")

    cutoff = DateTime.utc_now()
    expire(empty, cutoff)
    expire(uploaded, cutoff)

    assert {:error, :unresolvable_references, %{reason: :binding_expired}} =
             create_document(actor, "[late](#{uploaded.uri})")

    # The first deletion succeeds; the second is denied by storage.
    # The whole pending record must survive for retry.
    fail = start_supervised!({Agent, fn -> true end}, id: :delete_flag)

    Req.Test.stub(Storage, fn conn ->
      if conn.method == "DELETE" and
           conn.path_info == ["test-bucket", "attachments", uploaded.res_key] and
           Agent.get_and_update(fail, &{&1, false}) do
        Plug.Conn.send_resp(conn, 403, "")
      else
        object_request(conn, objects)
      end
    end)

    assert {:error, {:attachment_cleanup_failed, 1}} = CleanupWorker.perform(%Oban.Job{})
    refute Repo.get(Upload, Key.id(empty.res_key))
    assert Repo.get(Upload, Key.id(uploaded.res_key))
    assert :ok = CleanupWorker.perform(%Oban.Job{})
    assert :ok = CleanupWorker.perform(%Oban.Job{})
    assert Enum.map(Repo.all(Upload), & &1.id) == [Key.id(fresh.res_key)]
    refute object(objects, "attachment-uploads", uploaded.res_key)
    assert object(objects, "attachments", bound.res_key)
    assert object(objects, "attachment-uploads", fresh.res_key)
    assert {:error, :not_found} = Attachments.download_url(uploaded.uri)
  end

  test "concurrent cleanup waits for the binding transaction, then leaves committed bytes alone",
       %{objects: objects} do
    {actor, upload} =
      Sandbox.unboxed_run(Repo, fn ->
        actor = insert(:actor)
        {actor, application(actor)}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from a in Attachment, where: a.id == ^Key.id(upload.res_key))
        Repo.delete_all(from u in Upload, where: u.id == ^Key.id(upload.res_key))
        Repo.delete_all(from a in Actor, where: a.id == ^actor.id)
      end)
    end)

    stage(objects, upload)
    owner = self()

    binder =
      Task.async(fn ->
        receive do
          :bind ->
            Sandbox.unboxed_run(Repo, fn ->
              Repo.transact(fn repo ->
                :ok = Attachments.bind_references(repo, ["[file](#{upload.uri})"])
                send(owner, :pending_commit)

                receive do
                  :commit -> {:ok, :bound}
                end
              end)
            end)
        end
      end)

    Req.Test.allow(Storage, owner, binder.pid)
    send(binder.pid, :bind)
    assert_receive :pending_commit, 3_000

    cleaner =
      Task.async(fn ->
        receive do
          :clean ->
            Sandbox.unboxed_run(Repo, fn ->
              %{rows: [[backend]]} = SQL.query!(Repo, "SELECT pg_backend_pid()")
              send(owner, {:cleaner_backend, backend})
              Attachments.cleanup_expired(DateTime.add(upload.bind_expires_at, 1))
            end)
        end
      end)

    Req.Test.allow(Storage, owner, cleaner.pid)
    send(cleaner.pid, :clean)
    assert_receive {:cleaner_backend, backend}, 2_000
    assert_waiting(backend, System.monotonic_time(:millisecond) + 2_000)
    send(binder.pid, :commit)

    assert {:ok, :bound} = Task.await(binder)
    assert :ok = Task.await(cleaner)
    assert object(objects, "attachments", upload.res_key)

    assert {:ok, _, 300} =
             Sandbox.unboxed_run(Repo, fn -> Attachments.download_url(upload.uri) end)
  end

  test "a draft binding cannot reuse a general upload that an ordinary writer just bound", %{
    objects: objects
  } do
    supervisor = start_supervised!(Task.Supervisor)
    {actor, upload, version} = Sandbox.unboxed_run(Repo, &seed_competing_binding/0)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> cleanup_competing_binding(actor, upload, version) end)
    end)

    stage(objects, upload)
    caller = self()
    text = "[file](#{upload.uri})"

    contender =
      Sandbox.unboxed_run(Repo, fn ->
        {:ok, task} =
          Repo.transact(fn repo ->
            assert :ok = Attachments.bind_references(repo, [text])

            task =
              Task.Supervisor.async_nolink(supervisor, fn ->
                bind_competing(caller, actor, version, text)
              end)

            assert_receive {:dedicated_waiting, backend}, 3_000
            assert_waiting(backend, System.monotonic_time(:millisecond) + 3_000)
            {:ok, task}
          end)

        task
      end)

    assert {:error, {:validation_error, %{attachments: [_]}}} = Task.await(contender, 5_000)

    Sandbox.unboxed_run(Repo, fn ->
      assert %{is_dedicated: false, provenance: :general} =
               Repo.get!(Attachment, Key.id(upload.res_key))

      assert {:error, :not_found} = Dedicated.locate(Repo, location(version), upload.res_key)
    end)
  end

  defp seed_competing_binding do
    actor = insert(:actor)
    upload = application(actor)

    d =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    version = Repo.insert!(%DocumentRevision{document_id: d.id, creator_id: actor.id})
    {actor, upload, version}
  end

  defp cleanup_competing_binding(actor, upload, version) do
    Repo.delete_all(
      from x in "dedicated_attachment_references",
        where: x.document_id == type(^version.document_id, UUIDv7)
    )

    Repo.delete_all(from a in Attachment, where: a.id == ^Key.id(upload.res_key))
    Repo.delete_all(from u in Upload, where: u.id == ^Key.id(upload.res_key))
    Repo.delete!(Repo.get!(Document, version.document_id))
    Repo.delete!(actor)
  end

  defp bind_competing(caller, actor, version, text) do
    Sandbox.unboxed_run(Repo, fn ->
      %{rows: [[backend]]} = SQL.query!(Repo, "SELECT pg_backend_pid()")
      send(caller, {:dedicated_waiting, backend})

      Repo.transact(&bind_slot(&1, location(version), text, actor.id))
    end)
  end

  defp bind_slot(repo, location, text, actor_id) do
    with :ok <- Dedicated.bind(repo, location, [text], actor_id, fn _ -> true end),
         do: {:ok, :bound}
  end

  defp location(version),
    do: %{
      document_id: version.document_id,
      revision_id: version.id,
      annotation_id: nil,
      reply_id: nil
    }

  defp assert_waiting(backend, deadline) do
    case SQL.query!(Repo, "SELECT pg_blocking_pids($1)", [backend]).rows do
      [[[_blocker | _]]] ->
        :ok

      [[[]]] ->
        assert System.monotonic_time(:millisecond) < deadline,
               "expected cleanup to wait for binding"

        assert_waiting(backend, deadline)
    end
  end

  defp application(actor, type \\ "application/pdf") do
    {:ok, upload} =
      Attachments.prepare_upload(%{actor_id: actor.id, content_type: type, filename: "example"})

    upload
  end

  defp expire(application, cutoff) do
    Repo.get!(Upload, Key.id(application.res_key))
    |> Ecto.Changeset.change(bind_expires_at: cutoff)
    |> Repo.update!()
  end

  defp create_document(actor, markdown, title \\ "with attachment") do
    req = insert(:requirement)

    Documents.create_document(%{
      actor_id: actor.id,
      requirement_id: req.id,
      kind: :general,
      title: title,
      markdown: markdown
    })
  end

  defp revise(doc, revision, actor, content) do
    body_block = Enum.find(revision.blocks, &(&1.role == :body))

    Documents.create_revision(doc, %{
      actor_id: actor.id,
      base_revision_id: revision.id,
      block_ops: [
        %{
          op: "update",
          actor_id: actor.id,
          block_id: body_block.block_id,
          content: content
        }
      ]
    })
  end

  defp stage(objects, upload, bytes \\ @pdf, type \\ "application/pdf") do
    put_object(objects, "attachment-uploads", upload.res_key, bytes, type)
  end

  defp object(objects, prefix, id), do: Agent.get(objects, &Map.get(&1, {prefix, id}))

  defp put_object(objects, prefix, id, bytes, type) do
    etag = ~s("#{Base.encode16(:crypto.hash(:md5, bytes), case: :lower)}")

    Agent.update(
      objects,
      &Map.put(&1, {prefix, id}, %{bytes: bytes, content_type: type, etag: etag})
    )
  end

  defp object_request(conn, objects) do
    ["test-bucket", prefix, id] = conn.path_info

    case {conn.method, object(objects, prefix, id)} do
      {"HEAD", nil} ->
        Plug.Conn.send_resp(conn, 404, "")

      {"HEAD", info} ->
        conn
        |> Plug.Conn.put_resp_header("content-length", Integer.to_string(byte_size(info.bytes)))
        |> Plug.Conn.put_resp_header("content-type", info.content_type)
        |> Plug.Conn.put_resp_header("etag", info.etag)
        |> source_marker_header(Map.get(info, :source_marker))
        |> Plug.Conn.send_resp(200, "")

      {"GET", info} ->
        Plug.Conn.send_resp(conn, 200, info.bytes)

      {"PUT", _} ->
        copy(conn, objects, prefix, id)

      {"DELETE", nil} ->
        Plug.Conn.send_resp(conn, 404, "<Error><Code>NoSuchKey</Code></Error>")

      {"DELETE", _} ->
        Agent.update(objects, &Map.delete(&1, {prefix, id}))
        Plug.Conn.send_resp(conn, 204, "")
    end
  end

  defp copy(conn, objects, prefix, id) do
    assert prefix == "attachments"

    info = object(objects, "attachment-uploads", id)
    [marker] = Plug.Conn.get_req_header(conn, "x-fixture-identity")

    if not is_nil(object(objects, prefix, id)) or marker != info.etag do
      Plug.Conn.send_resp(conn, 412, "")
    else
      put_object(objects, prefix, id, info.bytes, "application/octet-stream")
      Agent.update(objects, &put_in(&1, [{prefix, id}, :source_marker], marker))
      Plug.Conn.send_resp(conn, 200, "")
    end
  end

  defp source_marker_header(conn, nil), do: conn

  defp source_marker_header(conn, marker),
    do: Plug.Conn.put_resp_header(conn, "x-fixture-source", marker)
end
