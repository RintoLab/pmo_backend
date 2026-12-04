defmodule RintoPMO.References.WebTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Documents
  alias RintoPMO.References.Web

  @origin "https://pmo.example.test:8443"

  setup do
    actor = insert(:actor)
    project = insert(:project)

    {:ok, document} =
      Documents.create_document(%{
        project_id: project.id,
        actor_id: actor.id,
        title: "Target",
        markdown: "Exact block"
      })

    [target] = document.latest_revision.blocks
    uri = "rinto://block/#{target.block_id}"
    current = "#{@origin}/documents/#{document.id}?block=#{target.block_id}"
    stable = "#{@origin}/r/block/#{target.block_id}"
    %{actor: actor, project: project, uri: uri, current: current, stable: stable}
  end

  test "both web inputs normalize before preview, block operations and whole/block proposal comparisons",
       ctx do
    %{actor: actor, project: project, uri: uri} = ctx
    stored = "## Section\n\n[标题](#{uri} \"tooltip\")"

    {:ok, source} =
      Documents.create_document(%{
        project_id: project.id,
        actor_id: actor.id,
        title: "Source",
        markdown: stored
      })

    [block] = source.latest_revision.blocks
    base = %{base_revision_id: source.latest_revision.id, agent_id: insert(:multica_agent).id}

    for url <- [ctx.current, ctx.stable] do
      input = String.replace(stored, uri, url)
      assert {:ok, [^stored]} = Documents.preview_blocks(input)

      assert {:error, :no_change_proposed, _} =
               Documents.propose_document(source, Map.put(base, :content, input))

      assert {:error, :no_change_proposed, _} =
               Documents.propose_block(
                 source,
                 Map.merge(base, %{block_id: block.block_id, content: input})
               )
    end

    input = "## Section\n\nRevised [标题](#{ctx.current})"
    revised = String.replace(input, ctx.current, uri)

    assert {:ok, %{proposals: [%{content: ^revised}]}} =
             Documents.propose_document(source, Map.put(base, :content, input))

    assert {:ok, %{proposals: [%{content: ^revised}]}} =
             Documents.propose_block(
               source,
               Map.merge(base, %{block_id: block.block_id, content: input})
             )

    assert {:ok, revision} =
             Documents.create_revision(source, %{
               "base_revision_id" => base.base_revision_id,
               "block_ops" => [
                 %{
                   "op" => "update",
                   "block_id" => block.block_id,
                   "actor_id" => actor.id,
                   "content" => input
                 }
               ]
             })

    assert [%{content: ^revised}] = revision.blocks
  end

  test "normalization changes the link destination only, not code, titles or external markdown",
       ctx do
    %{current: current, uri: uri} = ctx

    rest = """
      `[inline](#{current})`

    ~~~~ md
    [fenced](#{current})
    ~~~~

    [external label](<https://elsewhere.test/else> 'keep')
    ![not a link](#{current})
    """

    prefix = "汉字 [**作者**](<#{current}> 'original tooltip')\n\n"
    expected = "汉字 [**作者**](<#{uri}> 'original tooltip')\n\n" <> rest
    assert Web.normalize(prefix <> rest) == expected
    assert Web.normalize(expected) == expected
  end

  test "reference-style and angle links can change without rewriting shared definitions or code",
       ctx do
    %{current: current, uri: uri} = ctx

    rest = """

    ~~~md
    [fenced](#{current})
    ~~~

    ![image][same]

    [same]: #{current} 'tooltip'
    """

    original = "[author][same] and <#{current}>\n" <> rest
    expected = "[author](#{uri} \"tooltip\") and [#{current}](#{uri})\n" <> rest
    assert Web.normalize(original) == expected
  end

  test "the frontend origin must be HTTPS and must not carry URL data" do
    assert {:ok, %{host: "pmo.example.test", port: 8443}} = Web.parse_origin(@origin <> "/")

    for value <- [
          "http://local.test",
          "https://local.test:0",
          "https://local.test/a",
          "https://user@local.test",
          "https://local.test?x=1",
          "https://local.test/#fragment"
        ] do
      assert {:error, :invalid_origin} = Web.parse_origin(value)
    end
  end
end
