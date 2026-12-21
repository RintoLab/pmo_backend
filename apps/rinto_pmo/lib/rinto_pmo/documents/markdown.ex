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
  alias MDEx.Image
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

  @doc false
  def visible_text(markdown) do
    with {:ok, document} <- MDEx.parse_document(markdown, @options) do
      {:ok, document |> plain_nodes() |> IO.iodata_to_binary()}
    end
  end

  defp plain_nodes(%Text{literal: text}), do: text
  defp plain_nodes(%MDEx.Code{literal: text}), do: text
  defp plain_nodes(%MDEx.CodeBlock{literal: text}), do: [text, "\n"]
  defp plain_nodes(%MDEx.Image{}), do: []
  defp plain_nodes(%MDEx.SoftBreak{}), do: "\n"
  defp plain_nodes(%MDEx.LineBreak{}), do: "\n"

  defp plain_nodes(%{nodes: nodes, __struct__: kind}) do
    children = Enum.map(nodes, &plain_nodes/1)

    if kind in [MDEx.Paragraph, MDEx.Heading, MDEx.Item, MDEx.TableRow],
      do: [children, "\n"],
      else: children
  end

  defp plain_nodes(_), do: []

  @doc "Cuts D2 Markdown at top-level headings using source offsets, never rendering the AST."
  def split_source(""), do: {:ok, []}

  def split_source(markdown) when is_binary(markdown) do
    with {:ok, document} <- MDEx.parse_document(markdown, @options) do
      offsets = source_line_offsets(markdown)

      cuts =
        document.nodes
        |> Enum.flat_map(&heading_offset(&1, offsets))
        |> Enum.uniq()
        |> Enum.sort()
        |> attach_leading_whitespace(markdown)

      {:ok, source_pieces(markdown, cuts)}
    end
  end

  defp heading_offset(%Heading{level: level, sourcepos: %{start: {line, _}}}, offsets)
       when level <= @cut_depth do
    case Map.fetch(offsets, line) do
      {:ok, offset} when offset > 0 -> [offset]
      _ -> []
    end
  end

  defp heading_offset(_node, _offsets), do: []

  defp source_line_offsets(markdown) do
    offsets =
      for [{offset, length}] <- Regex.scan(~r/\r\n|\r|\n/, markdown, return: :index),
          do: offset + length

    [0 | offsets] |> Enum.with_index(1) |> Map.new(fn {offset, line} -> {line, offset} end)
  end

  defp attach_leading_whitespace([first | rest] = cuts, markdown) do
    if String.trim(binary_part(markdown, 0, first)) == "", do: rest, else: cuts
  end

  defp attach_leading_whitespace([], _markdown), do: []

  defp source_pieces(markdown, cuts) do
    {pieces, _} =
      Enum.map_reduce(cuts ++ [byte_size(markdown)], 0, fn stop, start ->
        {binary_part(markdown, start, stop - start), stop}
      end)

    pieces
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
  def links(markdown), do: links(markdown, fn _url -> false end)

  @doc "Also includes image nodes selected by their destination."
  @spec links(String.t(), (String.t() -> boolean())) :: {:ok, [link()]} | {:error, term()}
  def links(markdown, include_image?) when is_binary(markdown) do
    with {:ok, document} <- MDEx.parse_document(markdown, @options) do
      links =
        document
        |> Enum.filter(fn
          %Link{} -> true
          %Image{url: url} -> include_image?.(url)
          _other -> false
        end)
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
    case MDEx.parse_document(markdown, @options) do
      {:ok, document} -> rewrite_document(markdown, document, rewrite, %{})
      {:error, _reason} -> markdown
    end
  end

  defp rewrite_document(original, document, rewrite, urls) do
    lines = source_lines(original)

    {patches, expected, urls} =
      Enum.reduce(document, {[], [], urls}, fn
        %Link{url: url} = link, {patches, expected, urls} ->
          urls = Map.put_new_lazy(urls, url, fn -> rewrite.(url) end)
          replacement = Map.fetch!(urls, url)

          case replacement != url && destination_patch(link, replacement, lines, original) do
            {patch, signature} -> {[patch | patches], [signature | expected], urls}
            _ -> {patches, [link_signature(link) | expected], urls}
          end

        _node, acc ->
          acc
      end)

    with [_ | _] <- patches,
         {:ok, updated} <- apply_patches(original, Enum.sort(patches)),
         {:ok, parsed} <- MDEx.parse_document(updated, @options) do
      actual = for %Link{} = link <- parsed, do: link_signature(link)
      # comrak can cap reference expansions based on input length. Converting
      # a reference use to inline syntax leaves the definition alone and may
      # reveal more uses. Process those in the same write, never at the cost
      # of dropping or changing any previously visible link.
      expected = Enum.reverse(expected)

      cond do
        expected == actual ->
          updated

        String.contains?(original, "]:") and subsequence?(expected, actual) ->
          rewrite_document(updated, parsed, rewrite, urls)

        true ->
          original
      end
    else
      _ -> original
    end
  end

  # Source positions are byte columns. The destination may be on a later line;
  # comrak sometimes counts it in the last label line's column. Limit edits to
  # link spans and reparse to verify their labels, titles and destinations.
  defp destination_patch(%Link{sourcepos: pos} = link, replacement, lines, original) do
    with %{start: {line, column}, end: {last_line, last}} when column > 0 and last > 0 <- pos,
         {offset, length} when column <= length <- Map.get(lines, line),
         {finish, end_length} <- Map.get(lines, last_line),
         start = offset + column - 1,
         stop = source_end(original, finish, last, end_length),
         true <- stop > start do
      source = binary_part(original, start, stop - start)
      source_patch(source, start, link, replacement)
    else
      _ -> nil
    end
  end

  defp source_end(_original, finish, last, length) when last <= length, do: finish + last

  defp source_end(original, finish, last, _length) do
    offset = min(finish + last, byte_size(original))

    case :binary.match(original, "\n", scope: {offset, byte_size(original) - offset}) do
      {newline, 1} -> newline + 1
      :nomatch -> byte_size(original)
    end
  end

  defp source_patch(source, offset, %Link{url: url} = link, replacement) do
    case inline_destinations(source, url) do
      [{relative, size}] ->
        {{offset + relative, size, replacement}, {replacement, label_of(link), link.title}}

      [] ->
        explicit_destination(source, offset, link, replacement)

      _ambiguous ->
        nil
    end
  end

  # Neither a bare paste nor an angle autolink has an authored label. Use
  # the canonical URI as the default label, independent of the input spelling.
  defp explicit_destination(source, offset, %Link{url: url} = link, replacement) do
    if link.title == "" and (source == url or source == "<#{url}>") do
      patch = {offset, byte_size(source), "[#{replacement}](#{replacement})"}
      {patch, {replacement, replacement, ""}}
    else
      reference_use_patch(source, offset, link, replacement)
    end
  end

  # Render only the reference use; the adjacent source and shared definition
  # (which may still be used e.g. by an image) stay intact.
  defp reference_use_patch(source, offset, link, replacement) do
    paragraph = %MDEx.Paragraph{nodes: [%{link | url: replacement}]}

    with true <- String.starts_with?(source, "[") and String.ends_with?(source, "]"),
         {:ok, rendered} <- MDEx.to_markdown(%Document{nodes: [paragraph]}, @options) do
      patch = {offset, byte_size(source), String.trim_trailing(rendered, "\n")}
      {patch, {replacement, label_of(link), link.title}}
    else
      _ -> nil
    end
  end

  defp link_signature(%Link{} = link), do: {link.url, label_of(link), link.title}

  defp subsequence?([], _actual), do: true
  defp subsequence?([link | tail], [link | actual]), do: subsequence?(tail, actual)
  defp subsequence?(expected, [_extra | actual]), do: subsequence?(expected, actual)
  defp subsequence?(_expected, []), do: false

  defp inline_destinations(source, url) do
    ~r/\]\([ \t\r\n]*<?(https:\/\/[^\s<>()]+)(?=>|\s|\))/
    |> Regex.scan(source, return: :index, capture: :all_but_first)
    |> List.flatten()
    |> Enum.filter(fn {start, size} -> binary_part(source, start, size) == url end)
    |> disambiguate_destinations(source)
  end

  defp disambiguate_destinations([_, _ | _] = candidates, source) do
    # A linked image or the title itself can contain the same URL. Only the
    # outer destination is followed by the optional title and final paren.
    Enum.filter(candidates, fn {start, size} ->
      offset = start + size
      tail = binary_part(source, offset, byte_size(source) - offset)

      Regex.match?(
        ~r/\A>?\s*(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\((?:\\.|[^)\\])*\))?\s*\)\z/s,
        tail
      )
    end)
  end

  defp disambiguate_destinations(candidates, _source), do: candidates

  defp source_lines(markdown) do
    {lines, _offset} =
      markdown
      |> :binary.split("\n", [:global])
      |> Enum.with_index(1)
      |> Enum.map_reduce(0, fn {line, index}, offset ->
        {{index, {offset, byte_size(line)}}, offset + byte_size(line) + 1}
      end)

    Map.new(lines)
  end

  defp apply_patches(original, patches) do
    Enum.reduce_while(patches, {0, []}, fn {start, size, replacement}, {offset, acc} ->
      if start >= offset do
        prefix = binary_part(original, offset, start - offset)
        {:cont, {start + size, [replacement, prefix | acc]}}
      else
        {:halt, :overlap}
      end
    end)
    |> case do
      {offset, acc} ->
        {:ok,
         IO.iodata_to_binary(
           Enum.reverse(acc, [binary_part(original, offset, byte_size(original) - offset)])
         )}

      :overlap ->
        :error
    end
  end

  # A label is inline markdown -- `[**bold**](url)` is a link node holding a
  # strong node holding text -- so the literals are gathered from wherever they
  # sit rather than read off the first child.
  defp label_of(%{nodes: nodes}), do: literals(nodes)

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
