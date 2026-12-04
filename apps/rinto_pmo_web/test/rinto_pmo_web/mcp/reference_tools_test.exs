defmodule RintoPMOWeb.MCP.ReferenceToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  alias FastestMCP.Tools.Result
  alias RintoPMO.{Annotations, Documents, Links, MCPCredentials, References, Reviews}
  alias RintoPMOWeb.MCP.Servers.All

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
      insert(:block_proposal,
        document: document,
        base_revision: revision,
        block_id: block.block_id,
        content: "Exact proposal"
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

  test "each of the six identities round-trips through HTTP, both MCP tools and write-back",
       ctx do
    for {type, id, page, assert_body} <- samples(ctx) do
      uri = "rinto://#{type}/#{id}"
      path = "/r/#{type}/#{id}"
      web_url = @origin <> path

      redirect = get(human_conn(), path)
      assert redirected_to(redirect, 302) == page
      assert get_resp_header(redirect, "cache-control") == ["no-store"]

      for input <- [uri, web_url, @origin <> page] do
        resolved = call!(ctx.server, "reference_resolve", input)
        assert %Result{content: markdown, structured_content: identity} = resolved
        assert inspect(markdown) =~ web_url

        assert %{
                 "type" => ^type,
                 "id" => ^id,
                 "uri" => ^uri,
                 "web_url" => ^web_url,
                 "title" => title
               } = identity

        assert is_binary(title) and title != ""

        read = call!(ctx.server, "reference_read", input).structured_content
        assert {resource, ^identity} = Map.pop(read, "resource")
        assert_body.(resource)

        source = create_document(ctx.project.id, ctx.human_actor.id, "[作者标签](#{input} \"提示\")")
        assert [saved] = source.latest_revision.blocks
        assert saved.content == "[作者标签](#{uri} \"提示\")"
      end

      assert {:ok, ref} = References.parse(uri)
      assert length(Links.backlinks(ref)) == 3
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
      for tool <- ~w(reference_resolve reference_read) do
        assert refusal(ctx.server, tool, input) =~ "(not_convertible)"
      end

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
      assert refusal(ctx.server, "reference_read", input) =~ "(not_found)"
    end

    missing = get(human_conn(), "/r/block/#{block}")
    assert response(missing, 404)
    assert get_resp_header(missing, "location") == []
    assert get_resp_header(missing, "cache-control") == ["no-store"]

    for input <- [uri, stable] do
      markdown = "[Gone](#{input})"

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

  test "navigation and generic reads do not reveal targets without the existing credentials",
       ctx do
    path = "/r/annotation/#{ctx.annotation.id}"
    input = @origin <> path
    conn = get(build_conn(), path)
    assert response(conn, 401)
    assert get_resp_header(conn, "location") == []
    assert get_resp_header(conn, "cache-control") == ["no-store"]

    {:ok, _, token} =
      MCPCredentials.issue(ctx.human_actor, ctx.current_actor.id, [
        "tool:reference_resolve",
        "tool:reference_read",
        "tool:doc_show"
      ])

    auth = %{"authorization" => "Bearer #{token}"}

    for tool <- ~w(reference_resolve reference_read) do
      assert RintoPMOWeb.MCPHelpers.call(ctx.server, tool, %{"input" => input}, auth)
             |> RintoPMOWeb.MCPHelpers.refusal!() =~ "(reference_read_forbidden)"
    end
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

         assert [%{"content" => "## Exact block\n\nThe block body"}] =
                  data["latest_revision"]["blocks"]
       end},
      {"block", block, "/documents/#{doc}?block=#{block}",
       fn data ->
         assert %{
                  "block_id" => ^block,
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
                  "content" => "Exact proposal",
                  "status" => "live"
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
