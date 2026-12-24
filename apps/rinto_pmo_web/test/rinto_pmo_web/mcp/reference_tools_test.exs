defmodule RintoPMOWeb.MCP.ReferenceToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  alias RintoPMO.{
    Annotations,
    Documents,
    Links,
    References,
    Requirements,
    Reviews
  }

  alias RintoPMO.Documents.{NativeDocuments, WorkingCopies}
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @origin "https://pmo.example.test:8443"

  setup %{human_actor: actor} do
    stub_with(RintoPMO.DocumentsMock, Documents)
    stub_with(RintoPMO.AnnotationsMock, Annotations)

    document = create_document(actor.id, "## Exact block\n\nThe block body")
    revision = document.latest_revision
    [_title, block] = revision.blocks
    annotation = insert(:annotation, document: document, content: "Exact annotation")

    proposal =
      insert(:change_snapshot,
        document: document,
        base_revision: revision,
        change: %{
          "operation" => "update",
          "block_id" => block.block_id,
          "before" => block.content,
          "after" => "Exact proposal"
        }
      )

    requirement = insert(:requirement, description: "Exact requirement")
    {:ok, book} = Reviews.create_review(%{title: "草稿本"})

    {:ok, _} =
      RintoPMO.LegacyDraftFixture.create(book.id, %{
        title: "Directory entry",
        markdown: "Not expanded"
      })

    %{
      document: document,
      block: block,
      annotation: annotation,
      proposal: proposal,
      requirement: requirement,
      book: book,
      server: All
    }
  end

  test "each of the six identities round-trips through HTTP, link-convert, resource reads and write-back",
       ctx do
    {:ok, _, convert_only_token} =
      RintoPMOWeb.MCPHelpers.issue(ctx.human_actor, ctx.current_actor.id, ["tool:link-convert"])

    convert_auth = %{"authorization" => "Bearer #{convert_only_token}"}

    for {type, id, page, assert_body} <- samples(ctx) do
      uri = "rinto://#{type}/#{id}"
      path = "/r/#{type}/#{id}"
      web_url = @origin <> path

      conn = get(human_conn(), ~p"/api/v1/references/target/#{type}/#{id}")
      assert json_response(conn, 200) == %{"target_path" => page}
      assert get_resp_header(conn, "location") == []
      assert get_resp_header(conn, "cache-control") == ["no-store"]

      expected = %{
        "type" => type,
        "id" => id,
        "uri" => uri,
        "web_url" => web_url
      }

      for input <- [uri, web_url, @origin <> page] do
        converted = call!(ctx.server, "link-convert", input, convert_auth)
        assert converted == expected
        assert map_size(converted) == 4
        refute Map.has_key?(converted, "title")

        assert_body.(read!(ctx.server, input))

        source = create_document(ctx.human_actor.id, "[作者标签](#{input} \"提示\")")
        assert [_title, saved] = source.latest_revision.blocks
        assert saved.content == "[作者标签](#{uri} \"提示\")"
      end

      assert {:ok, ref} = References.parse(uri)
      assert length(Links.backlinks(ref)) == 3
    end
  end

  test "reading a requirement reference includes its Multica bindings without embedding unrelated data",
       %{requirement: requirement, server: server} do
    issue_id = Ecto.UUID.generate()

    assert {:ok, _} =
             Requirements.bind_requirement_issue(requirement.id, issue_id, "test-workspace")

    data = read!(server, "rinto://requirement/#{requirement.id}")

    assert data["multica_issues"] == [%{"issue_id" => issue_id, "url" => nil}]
    refute Map.has_key?(data, "project")
  end

  for form <- [:stable, :current_page] do
    @tag reference_form: form
    test "M1: preserves shared #{form} link and image targets across a block revision and proposal",
         ctx do
      target_id = ctx.block.block_id
      uri = "rinto://block/#{target_id}"

      url =
        case ctx.reference_form do
          :stable -> "#{@origin}/r/block/#{target_id}"
          :current_page -> "#{@origin}/documents/#{ctx.document.id}?block=#{target_id}"
        end

      submitted = """
      [a][r] and [b][r]

      [r]: #{url} 'shared title'

      ![img][r]
      """

      source = create_req_document(ctx.human_actor.id, "Before revision")
      [_title, block] = source.latest_revision.blocks
      block_id = block.block_id
      base_revision_id = source.latest_revision.id

      assert {:ok, _} =
               Documents.create_revision(source, %{
                 base_revision_id: base_revision_id,
                 block_ops: [
                   %{
                     op: :update,
                     block_id: block_id,
                     actor_id: ctx.human_actor.id,
                     content: submitted
                   }
                 ]
               })

      assert %{"id" => ^block_id, "content" => committed} =
               read!(ctx.server, "rinto://block/#{block_id}")

      assert_shared_targets(committed, uri, url)
      assert {:ok, formal} = Documents.formalize_document(source)
      head = Documents.get_document!(source.id).latest_revision.id

      assert {:ok, %{outcome: :working_copy_saved}} =
               Documents.update_content(formal, ctx.current_actor, %{
                 "base_revision_id" => head,
                 "block_ops" => [
                   %{
                     op: :update,
                     block_id: block_id,
                     content: submitted <> "\nNew prose"
                   }
                 ]
               })

      assert {:ok, %{proposals: [%{"id" => id}]}} =
               WorkingCopies.review(formal)

      assert %{"after" => proposed} = read!(ctx.server, "rinto://proposal/#{id}")

      assert_shared_targets(String.trim_trailing(proposed, "\n\nNew prose"), uri, url)
    end
  end

  test "wrong-parent pages convert purely while Resources and write-back still enforce parent ownership",
       ctx do
    wrong_doc = UUIDv7.generate()
    block = ctx.block.block_id
    annotation = ctx.annotation.id
    proposal = ctx.proposal.id

    for {type, id, wrong_url} <- [
          {"block", block, "#{@origin}/documents/#{wrong_doc}?block=#{block}"},
          {"annotation", annotation,
           "#{@origin}/documents/#{wrong_doc}?annotation=#{annotation}"},
          {"proposal", proposal, "#{@origin}/documents/#{wrong_doc}/proposals/#{proposal}"}
        ] do
      expected = %{
        "type" => type,
        "id" => id,
        "uri" => "rinto://#{type}/#{id}",
        "web_url" => "#{@origin}/r/#{type}/#{id}"
      }

      assert call!(ctx.server, "link-convert", wrong_url) == expected

      assert {:error, %FastestMCP.Error{code: :not_found}} =
               FastestMCP.read_resource(ctx.server, wrong_url,
                 auth_input: RintoPMOWeb.MCPHelpers.caller()
               )

      markdown = "[Wrong parent](#{wrong_url})"
      assert {:ok, [^markdown]} = Documents.preview_blocks(markdown)
    end
  end

  test "invalid addresses and unsupported types return distinct 422 errors without affecting write-back",
       ctx do
    doc = ctx.document.id
    block = ctx.block.block_id
    uuid = UUIDv7.generate()

    for input <- [
          "rinto://workset/#{ctx.book.id}",
          "#{@origin}/r/attachment/#{uuid}",
          "#{@origin}/r/task/#{uuid}",
          "rinto://fact/#{uuid}",
          "rinto://habit/#{uuid}",
          "rinto://skill/#{uuid}"
        ] do
      text = refusal(ctx.server, "link-convert", input)
      assert text =~ "server returned 422 (unsupported_link_type):"
      assert text =~ "draft_book"
      refute text =~ input
    end

    for input <- [
          "https://other.example.test:8443/documents/#{doc}?block=#{block}",
          "https://pmo.example.test/documents/#{doc}?block=#{block}",
          "#{@origin}/documents/#{doc}?block=#{block}&annotation=#{ctx.annotation.id}",
          "#{@origin}/documents/#{doc}?block=#{block}&block=#{block}",
          "#{@origin}/documents/#{doc}?revision=#{ctx.document.latest_revision.id}",
          "#{@origin}/documents/#{doc}/review?proposal=#{ctx.proposal.id}",
          "#{@origin}/documents/#{doc}#notes",
          "#{@origin}/documents/#{doc}?view=other",
          "#{@origin}/draft-books/#{ctx.book.id}/prototypes/#{uuid}",
          "#{@origin}/draft-books/#{ctx.book.id}/documents/#{uuid}",
          "#{@origin}/requirements",
          "#{@origin}/r/document/#{doc}?x=1",
          "#{@origin}/r/project/infra",
          "https://s3.example.test/attachments/object",
          "HTTPS://pmo.example.test:8443/r/document/#{doc}",
          "rinto://fact/#{uuid}?view=full",
          "rinto://attachment/#{uuid}.png"
        ] do
      text = refusal(ctx.server, "link-convert", input)
      assert text =~ "server returned 422 (invalid_link_address):"
      refute text =~ input

      assert {:error, %FastestMCP.Error{code: code}} =
               FastestMCP.read_resource(ctx.server, input,
                 auth_input: RintoPMOWeb.MCPHelpers.caller()
               )

      assert code in [:invalid_params, :not_found]
      markdown = "[Exact](#{input})"
      assert {:ok, [^markdown]} = Documents.preview_blocks(markdown)
    end
  end

  test "deleted blocks still convert purely while Resources, target API and write guard reject them",
       ctx do
    revision = ctx.document.latest_revision
    block = ctx.block.block_id
    uri = "rinto://block/#{block}"
    stable = "#{@origin}/r/block/#{block}"
    page = "#{@origin}/documents/#{ctx.document.id}?block=#{block}"

    expected = %{
      "type" => "block",
      "id" => block,
      "uri" => uri,
      "web_url" => stable
    }

    before_delete = call!(ctx.server, "link-convert", uri)

    assert {:ok, _} =
             NativeDocuments.update_content(
               ctx.document.id,
               ctx.human_actor,
               %{
                 "scope" => "native",
                 "scope_binding_id" => ctx.document.scope_binding_id,
                 "base_revision_id" => revision.id,
                 "expected_mode" => "direct",
                 "intent" => "publish_now",
                 "block_ops" => [%{"op" => "delete", "block_id" => block}]
               }
             )

    for input <- [uri, stable, page] do
      assert call!(ctx.server, "link-convert", input) == expected
      assert before_delete == expected

      assert {:error, %FastestMCP.Error{code: :not_found}} =
               FastestMCP.read_resource(ctx.server, input,
                 auth_input: RintoPMOWeb.MCPHelpers.caller()
               )
    end

    missing = get(human_conn(), ~p"/api/v1/references/target/block/#{block}")
    assert %{"error" => "not_found"} = payload = json_response(missing, 404)
    refute Map.has_key?(payload, "target_path")
    assert get_resp_header(missing, "location") == []
    assert get_resp_header(missing, "cache-control") == ["no-store"]

    for markdown <- [
          "[Gone](#{uri})",
          "[Gone](#{stable})",
          "[Gone][r] and [Again][r]\n\n[r]: #{stable} 'shared title'\n\n![img][r]"
        ] do
      assert {:error, :unresolvable_references, %{uris: [^uri]}} =
               Documents.preview_blocks(markdown)

      assert {:error, :unresolvable_references, %{uris: [^uri]}} =
               Documents.create_document(%{
                 title: "Source",
                 markdown: markdown,
                 actor_id: ctx.human_actor.id
               })
    end
  end

  test "link-convert returns the same pair before creation, after rename, and after archiving",
       ctx do
    missing_book_id = UUIDv7.generate()
    uri = "rinto://draft_book/#{missing_book_id}"

    assert call!(ctx.server, "link-convert", uri) == %{
             "type" => "draft_book",
             "id" => missing_book_id,
             "uri" => uri,
             "web_url" => "#{@origin}/r/draft_book/#{missing_book_id}"
           }

    book_uri = "rinto://draft_book/#{ctx.book.id}"
    before = call!(ctx.server, "link-convert", book_uri)

    assert {:ok, _} = Reviews.update_review(ctx.book.id, %{title: "改名草稿本"})
    assert call!(ctx.server, "link-convert", book_uri) == before

    assert {:ok, _} = Reviews.set_archived(ctx.book.id, true)
    assert call!(ctx.server, "link-convert", book_uri) == before
  end

  test "draft_book-create and requirement-create keep their existing response contracts without inline links",
       ctx do
    assert {:ok, book} =
             RintoPMOWeb.MCPHelpers.call(ctx.server, "draft_book-create", %{
               "title" => "No inline links"
             })

    book_json = book |> JSON.encode!() |> JSON.decode!()
    refute Map.has_key?(book_json, "uri")
    refute Map.has_key?(book_json, "web_url")

    assert {:ok, req} =
             RintoPMOWeb.MCPHelpers.call(ctx.server, "requirement-create", %{
               "title" => "No inline links req"
             })

    req_json = req |> JSON.encode!() |> JSON.decode!()
    refute Map.has_key?(req_json, "web_url")
  end

  defp samples(ctx) do
    doc = ctx.document.id
    block = ctx.block.block_id
    annotation = ctx.annotation.id
    proposal = ctx.proposal.id
    requirement = ctx.requirement.id
    book = ctx.book.id

    [
      {"document", doc, "/documents/#{doc}",
       fn data ->
         assert data["id"] == doc

         assert data["markdown"] == "## Exact block\n\nThe block body"
       end},
      {"block", block, "/documents/#{doc}?block=#{block}",
       fn data ->
         assert %{
                  "id" => ^block,
                  "document_id" => ^doc,
                  "content" => "## Exact block\n\nThe block body"
                } = data
       end},
      {"annotation", annotation, "/documents/#{doc}?annotation=#{annotation}",
       fn data ->
         assert %{"id" => ^annotation, "document_id" => ^doc, "content" => "Exact annotation"} =
                  data
       end},
      {"proposal", proposal, "/documents/#{doc}/proposals/#{proposal}",
       fn data ->
         assert %{
                  "id" => ^proposal,
                  "document_id" => ^doc,
                  "after" => "Exact proposal",
                  "published_revision_id" => nil
                } = data
       end},
      {"requirement", requirement, "/requirements/#{requirement}",
       fn data ->
         assert %{"id" => ^requirement, "description" => "Exact requirement"} = data
         refute Map.has_key?(data, "project")
       end},
      {"draft_book", book, "/draft-books/#{book}",
       fn data ->
         assert %{
                  "id" => ^book,
                  "title" => "草稿本",
                  "documents" => [%{"title" => "Directory entry"}]
                } = data

         refute inspect(data) =~ "Not expanded"
       end}
    ]
  end

  defp assert_shared_targets(markdown, uri, url) do
    assert [links, definition, image] = String.split(markdown, "\n\n")
    assert definition == "[r]: #{url} 'shared title'"
    assert [first, second] = String.split(links, " and ")

    # Parse each use with the actual saved definition: comrak can limit how
    # often a long reference destination is expanded within one document.
    assert %MDEx.Link{url: ^uri, title: "shared title", nodes: [%MDEx.Text{literal: "a"}]} =
             parse_shared_use(first, definition)

    assert %MDEx.Link{url: second_url, title: "shared title", nodes: [%MDEx.Text{literal: "b"}]} =
             parse_shared_use(second, definition)

    assert second_url in [uri, url]

    assert %MDEx.Image{url: ^url, title: "shared title", nodes: [%MDEx.Text{literal: "img"}]} =
             parse_shared_use(image, definition)
  end

  defp parse_shared_use(use, definition) do
    assert {:ok, %MDEx.Document{nodes: [%MDEx.Paragraph{nodes: [node]}]}} =
             MDEx.parse_document(use <> "\n\n" <> definition)

    node
  end

  defp create_document(actor, markdown) do
    {:ok, document} =
      Documents.create_document(%{
        actor_id: actor,
        title: "Reference specimen",
        markdown: markdown
      })

    document
  end

  defp create_req_document(actor, markdown) do
    req = insert(:requirement)

    {:ok, document} =
      Documents.create_document(%{
        actor_id: actor,
        requirement_id: req.id,
        kind: :general,
        title: "Reference specimen",
        markdown: markdown
      })

    document
  end

  defp human_conn do
    put_req_header(build_conn(), "authorization", "Bearer test-actor-token")
  end

  defp read!(server, input) do
    assert {:ok, %{contents: [%{content: text}]}} =
             FastestMCP.read_resource(server, input, auth_input: RintoPMOWeb.MCPHelpers.caller())

    JSON.decode!(text)
  end

  defp call!(server, tool, input, auth \\ RintoPMOWeb.MCPHelpers.caller()) do
    assert {:ok, %{} = result} =
             RintoPMOWeb.MCPHelpers.call(server, tool, %{"input" => input}, auth)

    result |> JSON.encode!() |> JSON.decode!()
  end

  defp refusal(server, tool, input) do
    RintoPMOWeb.MCPHelpers.call(server, tool, %{"input" => input})
    |> RintoPMOWeb.MCPHelpers.refusal!()
  end
end
