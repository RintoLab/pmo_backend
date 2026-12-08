defmodule RintoPMOWeb.MCP.ReferenceToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  alias FastestMCP.Tools.Result

  alias RintoPMO.{
    Annotations,
    Documents,
    Links,
    MCPCredentials,
    References,
    Requirements,
    Reviews
  }

  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @origin "https://pmo.example.test:8443"

  setup %{human_actor: actor} do
    stub_with(RintoPMO.DocumentsMock, Documents)
    stub_with(RintoPMO.AnnotationsMock, Annotations)

    project = insert(:project)
    document = create_document(project.id, actor.id, "## Exact block\n\nThe block body")
    revision = document.latest_revision
    [block] = revision.blocks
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

    requirement = insert(:requirement, project: project, description: "Exact requirement")
    {:ok, book} = Reviews.create_review(%{title: "草稿本"})

    {:ok, _} =
      Reviews.create_document(book.id, %{title: "Directory entry", markdown: "Not expanded"})

    %{
      document: document,
      block: block,
      annotation: annotation,
      proposal: proposal,
      requirement: requirement,
      book: book,
      project: project,
      server: All
    }
  end

  test "each of the six identities round-trips through HTTP, resource reads and write-back",
       ctx do
    for {type, id, page, assert_body} <- samples(ctx) do
      uri = "rinto://#{type}/#{id}"
      path = "/r/#{type}/#{id}"
      web_url = @origin <> path

      conn = get(human_conn(), ~p"/api/v1/references/target/#{type}/#{id}")
      assert json_response(conn, 200) == %{"target_path" => page}
      assert get_resp_header(conn, "location") == []
      assert get_resp_header(conn, "cache-control") == ["no-store"]

      for input <- [uri, web_url, @origin <> page] do
        if type in ~w(requirement draft_book) do
          assert refusal(ctx.server, "reference-resolve", input) =~ "(reference_read_forbidden)"
        else
          resolved = call!(ctx.server, "reference-resolve", input)
          assert %Result{content: markdown, structured_content: identity} = resolved
          assert inspect(markdown) =~ web_url

          assert %{
                   "type" => ^type,
                   "id" => ^id,
                   "uri" => ^uri,
                   "web_url" => ^web_url,
                   "title" => title
                 } = identity

          assert map_size(identity) == 5
          assert is_binary(title) and title != ""
        end

        assert_body.(read!(ctx.server, input))

        source = create_document(ctx.project.id, ctx.human_actor.id, "[作者标签](#{input} \"提示\")")
        assert [saved] = source.latest_revision.blocks
        assert saved.content == "[作者标签](#{uri} \"提示\")"
      end

      assert {:ok, ref} = References.parse(uri)
      assert length(Links.backlinks(ref)) == 3
    end
  end

  test "reading a requirement reference includes its Multica bindings without loading project data",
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

      source = create_document(ctx.project.id, ctx.human_actor.id, "Before revision")
      [block] = source.latest_revision.blocks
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
                     "op" => "update",
                     "block_id" => block_id,
                     "content" => submitted <> "\nNew prose"
                   }
                 ]
               })

      assert {:ok, %{proposals: [%{"id" => id}]}} =
               WorkingCopies.review(formal)

      assert %{"after" => proposed} = read!(ctx.server, "rinto://proposal/#{id}")

      assert_shared_targets(String.trim_trailing(proposed, "\n\nNew prose"), uri, url)
    end
  end

  test "a non-lossless URL stays literal and does not miss by falling back to its parent", ctx do
    doc = ctx.document.id
    block = ctx.block.block_id

    for input <- [
          "https://other.example.test:8443/documents/#{doc}?block=#{block}",
          "https://pmo.example.test/documents/#{doc}?block=#{block}",
          "#{@origin}/documents/#{UUIDv7.generate()}?block=#{block}",
          "#{@origin}/documents/#{doc}?block=#{block}&annotation=#{ctx.annotation.id}",
          "#{@origin}/documents/#{doc}?block=#{block}&block=#{block}",
          "#{@origin}/documents/#{doc}?revision=#{ctx.document.latest_revision.id}",
          "#{@origin}/documents/#{doc}/review?proposal=#{ctx.proposal.id}",
          "#{@origin}/documents/#{doc}#notes",
          "#{@origin}/documents/#{doc}?view=other",
          "#{@origin}/draft-books/#{ctx.book.id}/prototypes/#{UUIDv7.generate()}",
          "#{@origin}/draft-books/#{ctx.book.id}/documents/#{UUIDv7.generate()}",
          "#{@origin}/requirements",
          "#{@origin}/r/document/#{doc}?x=1",
          "rinto://workset/#{ctx.book.id}",
          "#{@origin}/r/attachment/#{UUIDv7.generate()}",
          "#{@origin}/r/task/#{UUIDv7.generate()}",
          "#{@origin}/r/project/#{ctx.project.id}",
          "https://s3.example.test/attachments/object"
        ] do
      assert refusal(ctx.server, "reference-resolve", input) =~ "(not_convertible)"

      assert {:error, %FastestMCP.Error{code: code}} =
               FastestMCP.read_resource(ctx.server, input,
                 auth_input: RintoPMOWeb.MCPHelpers.caller()
               )

      assert code in [:invalid_params, :not_found]
      markdown = "[Exact](#{input})"
      assert {:ok, [^markdown]} = Documents.preview_blocks(markdown)
    end
  end

  test "deleted blocks do not navigate and stable links still run the existing write guard",
       ctx do
    revision = ctx.document.latest_revision
    block = ctx.block.block_id
    uri = "rinto://block/#{block}"
    stable = "#{@origin}/r/block/#{block}"

    assert {:ok, _} =
             Documents.create_revision(ctx.document, %{
               base_revision_id: revision.id,
               block_ops: [%{op: :delete, block_id: block, actor_id: ctx.human_actor.id}]
             })

    for input <- [uri, stable, "#{@origin}/documents/#{ctx.document.id}?block=#{block}"] do
      assert refusal(ctx.server, "reference-resolve", input) =~ "(not_found)"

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
                 project_id: ctx.project.id,
                 actor_id: ctx.human_actor.id
               })
    end
  end

  test "generic reads do not reveal targets without the corresponding capability", ctx do
    input = "#{@origin}/r/annotation/#{ctx.annotation.id}"

    {:ok, _, token} =
      MCPCredentials.issue(ctx.human_actor, ctx.current_actor.id, [
        "tool:reference-resolve",
        "tool:document-get_content"
      ])

    auth = %{"authorization" => "Bearer #{token}"}

    assert RintoPMOWeb.MCPHelpers.call(ctx.server, "reference-resolve", %{"input" => input}, auth)
           |> RintoPMOWeb.MCPHelpers.refusal!() =~ "(reference_read_forbidden)"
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

  defp create_document(project, actor, markdown) do
    {:ok, document} =
      Documents.create_document(%{
        project_id: project,
        actor_id: actor,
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

  defp call!(server, tool, input) do
    assert {:ok, %Result{} = result} =
             RintoPMOWeb.MCPHelpers.call(server, tool, %{"input" => input})

    refute result.is_error
    %{result | structured_content: result.structured_content |> JSON.encode!() |> JSON.decode!()}
  end

  defp refusal(server, tool, input) do
    RintoPMOWeb.MCPHelpers.call(server, tool, %{"input" => input})
    |> RintoPMOWeb.MCPHelpers.refusal!()
  end
end
