defmodule RintoPMO.Documents.Markdown do
  @moduledoc """
  Cuts an authored Markdown body into document blocks at its headings.

  This is the one place a document's structure is inferred rather than stated.
  Everything downstream -- `RintoPMO.Documents.BlockOps`, proposals, annotations
  -- works on blocks that already exist, so the grain chosen here is the grain
  the whole collaboration model gets.

  ## Why H1, H2 and H3

  Contention is detected per block: two live proposals on one block *is* the
  conflict (`RintoPMO.Documents`). That test only stays useful while a block is
  roughly a section -- coarse blocks make two unrelated edits collide routinely,
  and most of those collisions are false, two topics having touched different
  sentences of one large block.

  Real documents hang several `###` subsections under one `##`, so cutting at
  `##` alone yields blocks far larger than that assumption tolerates. `####` and
  deeper stay with their parent: past three levels a fragment stops being
  something a person can review on its own.

  `#` cuts like the rest. A document's title is a separate field and is never
  read out of the body, so an H1 here is ordinary structure and a body may carry
  several. Exempting only the shallowest level would glue the second `#` onto
  whatever preceded it -- the inconsistency would be the exemption, not the cut.

  ## Why the AST, not the lines

  Headings are found by parsing, so `##` inside a fenced code block, an indented
  code block, or an HTML block is content and does not cut. The block bodies are
  then rendered back from the AST, which means they are normalised Markdown
  rather than the author's exact bytes: bullets become `-`, tables get padded
  delimiter rows. Escapes a re-parse would not need are stripped, so a form
  CommonMark itself does not treat as emphasis -- `**验收：**发布` -- keeps its
  asterisks instead of coming back as `\\*\\*`. That is accepted -- the content
  is Markdown, not text that happens to look like it, and normalising once at
  the door beats storing near-identical spellings of the same block.

  One artifact is worth knowing about: a list immediately followed by a code
  block or another list comes back with an `<!-- end list -->` between them.
  The renderer needs it -- without the separator the two would merge when the
  block is read back -- so it is left alone. It is invisible wherever the block
  is rendered, and visible only to someone editing the block's source.
  """

  alias MDEx.Document
  alias MDEx.Heading
  alias MDEx.Link
  alias MDEx.Text

  # Both directions share these: an extension that is off while parsing turns a
  # table into an escaped paragraph, and one that is off while rendering turns
  # the parsed table back into pipes nothing will read as a table again.
  @options [
    extension: [
      strikethrough: true,
      table: true,
      autolink: true,
      tasklist: true,
      footnotes: true
    ],
    render: [
      # Renders each paragraph on one line. Any other width would rewrap the
      # author's prose, which shows up as noise in every later diff.
      width: 0,
      # Without this a code block that carries no language degrades into an
      # indented one, which reads as a different thing to anyone who opens the
      # block to edit it.
      prefer_fenced: true,
      # CommonMark's flanking rules do not treat `**验收：**发布` as emphasis:
      # the closing `**` sits after punctuation and before a letter, so it is
      # not right-flanking. The renderer would otherwise escape those asterisks,
      # and a client that *does* honour that form as bold would then see
      # literals. Dropping escapes a re-parse does not need leaves the author's
      # `**` in place.
      experimental_minimize_commonmark: true
    ]
  ]

  @cut_depth 3

  @doc """
  Splits `markdown` into block contents, in document order.

  Content before the first heading becomes its own leading block. Sections that
  are blank after trimming are dropped, so blank lines between sections and a
  trailing newline cost nothing. Blank input yields `{:ok, []}`.

  ## Examples

      iex> RintoPMO.Documents.Markdown.split("## One\\n\\nfirst\\n\\n### Two\\n\\nsecond")
      {:ok, ["## One\\n\\nfirst", "### Two\\n\\nsecond"]}

      iex> RintoPMO.Documents.Markdown.split("preamble\\n\\n## One\\n\\nfirst")
      {:ok, ["preamble", "## One\\n\\nfirst"]}
  """
  @spec split(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def split(markdown) when is_binary(markdown) do
    with {:ok, document} <- MDEx.parse_document(markdown, @options) do
      document.nodes
      |> sections()
      |> render_all(document)
    end
  end

  @typedoc """
  One markdown link, as `links/1` reports it.

  `position` is the link's index among the links of the body it was read from,
  counting from zero.
  """
  @type link :: %{url: String.t(), label: String.t(), position: non_neg_integer()}

  @doc """
  Lists the links in `markdown`, in document order.

  Every link, whatever its destination -- this module knows Markdown, not what
  a URL means. `RintoPMO.References` is what decides which of these point at
  something in this system.

  ## Why this and not a parsed tree

  Reference extraction needs the same extensions `split/1` parses with, and
  handing out either the option list or the tree would leave getting that right
  to the caller. Neither failure is loud: a caller that parses without `table`
  sees a table as an escaped paragraph, and a caller that walks the tree itself
  has to know that a heading inside a list item is not top level.

  Returning the links themselves keeps the whole MDEx dependency inside this
  module, which is where it already was.

  ## Why the AST, not a regular expression

  Same reason `split/1` cuts on parsed headings: a link written inside a fenced
  or indented code block is content, and MDEx does not produce a link node
  there, so it is skipped without anything having to recognise a fence. Links
  inside block quotes and list items *are* reported -- they are ordinary prose
  that happens to be nested.

  Note that `autolink` is on, so a bare URL in the text is a link too, and its
  label is the URL itself.

  ## Examples

      iex> RintoPMO.Documents.Markdown.links("see [one](https://example.com)")
      {:ok, [%{url: "https://example.com", label: "one", position: 0}]}

      iex> RintoPMO.Documents.Markdown.links("```\\n[one](https://example.com)\\n```")
      {:ok, []}
  """
  @spec links(String.t()) :: {:ok, [link()]} | {:error, term()}
  def links(markdown) when is_binary(markdown) do
    with {:ok, document} <- MDEx.parse_document(markdown, @options) do
      links =
        document
        |> Enum.filter(&match?(%Link{}, &1))
        |> Enum.with_index()
        |> Enum.map(fn {link, position} ->
          %{url: link.url, label: label_of(link), position: position}
        end)

      {:ok, links}
    end
  end

  @doc "Changes link destinations, not their labels, titles, images or code literals."
  @spec rewrite_links(String.t(), (String.t() -> String.t())) :: String.t()
  def rewrite_links(markdown, rewrite) do
    with {:ok, document} <- MDEx.parse_document(markdown, @options),
         replacements when map_size(replacements) > 0 <- link_replacements(document, rewrite) do
      rewrite_document(document, replacements, markdown)
    else
      _unchanged -> markdown
    end
  end

  defp link_replacements(document, rewrite) do
    document
    |> Enum.flat_map(fn
      %Link{url: url} -> [url]
      _node -> []
    end)
    |> Enum.uniq()
    |> Map.new(&{&1, rewrite.(&1)})
    |> Map.reject(fn {before, after_url} -> before == after_url end)
  end

  defp rewrite_document(document, replacements, original) do
    lines = source_lines(original)
    # A definition requires a closing bracket immediately followed by a colon.
    # This is a conservative guard, not an attempt to parse definitions: the
    # AST can omit them, even when the original still has reference-style uses.
    possible_definition? = String.contains?(original, "]:")

    patches =
      for %Link{url: url} = link <- document, replacement = replacements[url] do
        destination_patch(link, replacement, lines)
      end

    with true <- Enum.all?(patches, &match?({_, _, _}, &1)),
         patched <- Enum.reduce(Enum.sort_by(patches, &elem(&1, 0), :desc), original, &patch/2),
         {:ok, parsed} <- MDEx.parse_document(patched, @options),
         expected = link_signatures(document, replacements),
         actual = link_signatures(parsed, %{}),
         true <- preserved_links?(expected, actual, replacements, possible_definition?) do
      patched
    else
      _ when possible_definition? -> original
      _ -> render_rewritten(document, replacements, original)
    end
  end

  # MDEx uses byte columns. Prefer a source edit so blocks that otherwise
  # store Markdown verbatim don't reformat the prose around a changed link.
  # The parser remains authoritative when a source position is approximate.
  defp destination_patch(%Link{sourcepos: pos} = link, replacement, lines) do
    with %{start: {line, start}, end: {line, last}} when start > 0 <- pos,
         {offset, text} <- Map.get(lines, line),
         true <- last >= start and last <= byte_size(text) do
      source = binary_part(text, start - 1, last - start + 1)
      source_patch(source, offset + start - 1, link, replacement)
    else
      _ -> nil
    end
  end

  defp source_patch(source, offset, %Link{url: url} = link, replacement) do
    case inline_destinations(source, url) do
      [{relative, size}] ->
        {offset + relative, size, replacement}

      [] ->
        explicit_destination(source, offset, link, replacement)

      _ambiguous ->
        nil
    end
  end

  # A reference-style link or autolink needs an explicit destination. Render
  # only the link; adjacent spans and shared link definitions stay intact.
  defp explicit_destination(source, offset, link, replacement) do
    paragraph = %MDEx.Paragraph{nodes: [%{link | url: replacement}]}

    with true <- standalone_label?(source, link.url),
         {:ok, rendered} <- MDEx.to_markdown(%Document{nodes: [paragraph]}, @options) do
      {offset, byte_size(source), String.trim_trailing(rendered, "\n")}
    else
      _ -> nil
    end
  end

  defp standalone_label?(source, url) do
    source == url or source == "<#{url}>" or
      (String.starts_with?(source, "[") and String.ends_with?(source, "]"))
  end

  defp link_signatures(document, replacements) do
    for %Link{} = link <- document do
      {Map.get(replacements, link.url, link.url), label_of(link), link.title}
    end
  end

  defp preserved_links?(expected, actual, _replacements, false), do: expected == actual

  defp preserved_links?(expected, actual, replacements, true),
    do: preserves_known_links?(expected, actual, replacements)

  # comrak may cap how often it expands a long reference definition. Turning
  # its first use into an inline link can reveal another use on reparse. Accept
  # such additions only for the untouched original URLs, keeping every known
  # link (with its rewritten URL, label and title) in the same order.
  defp preserves_known_links?([], [], _replacements), do: true

  defp preserves_known_links?([link | expected], [link | actual], replacements),
    do: preserves_known_links?(expected, actual, replacements)

  defp preserves_known_links?(expected, [{url, _label, _title} | actual], replacements),
    do: Map.has_key?(replacements, url) and preserves_known_links?(expected, actual, replacements)

  defp preserves_known_links?(_expected, _actual, _replacements), do: false

  defp inline_destinations(source, url) do
    ~r/\]\([ \t]*<?(https:\/\/[^\s<>()]+)(?=>|[ \t]|\))/
    |> Regex.scan(source, return: :index, capture: :all_but_first)
    |> List.flatten()
    |> Enum.filter(fn {start, size} -> binary_part(source, start, size) == url end)
  end

  defp source_lines(markdown) do
    {lines, _offset} =
      markdown
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.map_reduce(0, fn {line, index}, offset ->
        {{index, {offset, line}}, offset + byte_size(line) + 1}
      end)

    Map.new(lines)
  end

  defp patch({start, size, replacement}, original) do
    <<prefix::binary-size(^start), _destination::binary-size(^size), suffix::binary>> = original
    prefix <> replacement <> suffix
  end

  defp render_rewritten(document, replacements, original) do
    updated =
      MDEx.Document.update_nodes(document, Link, fn link ->
        %{link | url: Map.get(replacements, link.url, link.url)}
      end)

    case MDEx.to_markdown(updated, @options) do
      {:ok, rendered} ->
        if String.ends_with?(original, "\n"),
          do: rendered,
          else: String.trim_trailing(rendered, "\n")

      {:error, _reason} ->
        original
    end
  end

  # A label is inline markdown -- `[**bold**](url)` is a link node holding a
  # strong node holding text -- so the literals are gathered from wherever they
  # sit rather than read off the first child.
  defp label_of(%Link{nodes: nodes}), do: literals(nodes)

  defp literals(nodes) when is_list(nodes), do: Enum.map_join(nodes, &literal/1)

  defp literal(%Text{literal: literal}), do: literal
  defp literal(%MDEx.Code{literal: literal}), do: literal
  defp literal(%{nodes: nodes}) when is_list(nodes), do: literals(nodes)
  defp literal(_node), do: ""

  # Top-level nodes only: a heading nested inside a list item or a block quote
  # belongs to that structure and cutting there would leave both halves invalid.
  defp sections(nodes) do
    nodes
    |> Enum.reduce([], fn
      %Heading{level: level} = heading, sections when level <= @cut_depth ->
        [[heading] | sections]

      node, [] ->
        [[node]]

      node, [current | rest] ->
        [[node | current] | rest]
    end)
    |> Enum.map(&Enum.reverse/1)
    |> Enum.reverse()
  end

  defp render_all(sections, %Document{} = document) do
    sections
    |> Enum.reduce_while({:ok, []}, fn section, {:ok, rendered} ->
      case render(document, section) do
        {:ok, ""} -> {:cont, {:ok, rendered}}
        {:ok, content} -> {:cont, {:ok, [content | rendered]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rendered} -> {:ok, Enum.reverse(rendered)}
      error -> error
    end
  end

  defp render(%Document{} = document, section) do
    with {:ok, markdown} <- MDEx.to_markdown(%Document{document | nodes: section}, @options) do
      {:ok, String.trim(markdown)}
    end
  end
end
