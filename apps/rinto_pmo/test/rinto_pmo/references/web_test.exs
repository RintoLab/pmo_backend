defmodule RintoPMO.References.WebTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.{Actors, Documents, Projects, PromptShortcuts}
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
        markdown: String.replace(stored, uri, ctx.stable),
        change_summary: "See #{ctx.stable}"
      })

    summary = "See [#{uri}](#{uri})"
    assert source.latest_revision.change_summary == summary
    [block] = source.latest_revision.blocks
    assert block.content == stored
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

    assert {:ok, %{proposals: [%{id: proposal, content: ^revised, change_summary: ^summary}]}} =
             Documents.propose_document(
               source,
               Map.merge(base, %{content: input, change_summary: "See #{ctx.current}"})
             )

    assert {:ok, %{proposal: %{decided_reason: ^summary}}} =
             Documents.reject_proposal(source, proposal, actor.id, "See #{ctx.stable}")

    assert {:ok, %{proposals: [%{content: ^revised}]}} =
             Documents.propose_block(
               source,
               Map.merge(base, %{block_id: block.block_id, content: input})
             )

    assert {:ok, revision} =
             Documents.create_revision(source, %{
               "base_revision_id" => base.base_revision_id,
               "change_summary" => "See #{ctx.current}",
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
    assert revision.change_summary == summary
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
    expected = "[author](#{uri} \"tooltip\") and [#{uri}](#{uri})\n" <> rest
    assert Web.normalize(original) == expected
  end

  test "bare and angle addresses have one stored form without changing authored labels", ctx do
    tail = """

    `#{ctx.current}`

    ~~~txt
    #{ctx.stable}
    ~~~

    #{ctx.current}&revision=123
    https://other.example.test:8443/r/block/#{String.split(ctx.uri, "/") |> List.last()}
    """

    canonical = "[#{ctx.uri}](#{ctx.uri})"
    expected = "中文 #{canonical}. Then [target](#{ctx.uri} 'keep').\n" <> tail

    for url <- [ctx.current, ctx.stable], pasted <- [url, "<#{url}>"] do
      assert Web.normalize("中文 #{pasted}. Then [target](#{url} 'keep').\n" <> tail) == expected
    end

    assert Web.normalize(expected) == expected
    assert Web.normalize("<#{ctx.uri}>") == "<#{ctx.uri}>"
    assert Web.normalize("[#{ctx.current}](#{ctx.uri})") == "[#{ctx.current}](#{ctx.uri})"
  end

  test "shared definitions with capped expansions stay intact and all visible prose links converge",
       ctx do
    uses = "[one][same] [two][same] [same][] [same]"

    tail =
      "\n\n![image][same] [unrelated][other]\n\n[same]: #{ctx.current}\n[other]: https://example.com\n"

    normalized = Web.normalize(uses <> tail)

    assert normalized ==
             "[one](#{ctx.uri}) [two](#{ctx.uri}) [same](#{ctx.uri}) [same](#{ctx.uri})" <> tail

    assert Web.normalize(normalized) == normalized
  end

  test "a multiline Markdown link preserves its layout and title alongside a definition", ctx do
    original = "[label\nline](\n  #{ctx.current}\n  'title')\n\n[other]: https://example.com\n"
    assert Web.normalize(original) == String.replace(original, ctx.current, ctx.uri)
  end

  test "a linked image and its enclosing link may share the same URL", ctx do
    label = "![image](#{ctx.current})"
    title = "Keep [this example](#{ctx.current})"
    original = ~s{[#{label}](#{ctx.current} "#{title}")}
    expected = ~s{[#{label}](#{ctx.uri} "#{title}")}
    assert Web.normalize(original) == expected
  end

  test "other authored descriptions and prompts normalize without changing metadata", ctx do
    expected = "Read [#{ctx.uri}](#{ctx.uri})"
    stable = "Read #{ctx.stable}"
    current = "Read #{ctx.current}"
    changed = "Updated " <> expected

    assert {:ok, project} =
             Projects.create_project(%{name: "Other", slug: "other", description: stable})

    assert project.description == expected

    assert {:ok, %{description: ^changed}} =
             Projects.update_project(project, %{"description" => "Updated " <> current})

    assert {:ok, actor} =
             Actors.create_actor(%{
               kind: :human,
               name: "Operator",
               description: current,
               avatar_url: ctx.stable
             })

    assert %{description: ^expected, avatar_url: avatar} = actor
    assert avatar == ctx.stable

    assert {:ok, %{description: ^changed, avatar_url: ^avatar}} =
             Actors.update_actor(actor, %{description: "Updated " <> stable})

    assert {:ok, shortcut} =
             PromptShortcuts.create_shortcut(%{
               label: "Review",
               resource_type: "document",
               prompt: current
             })

    assert shortcut.prompt == expected

    assert {:ok, %{prompt: ^changed}} =
             PromptShortcuts.update_shortcut(shortcut, %{"prompt" => "Updated " <> stable})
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
