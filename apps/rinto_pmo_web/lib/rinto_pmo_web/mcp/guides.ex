defmodule RintoPMOWeb.MCP.Guides do
  @moduledoc """
  The repository's skills, served as the `guide` tool.

  `skills/<bundle>/<skill>/SKILL.md` stays the only registry and metadata source.
  Each skill's `MCP.md` companion supplies its MCP-native body. Both files are
  embedded at compilation, so a release needs no installed skill files.
  Adding or removing a skill recompiles this module (`__mix_recompile__?/0`);
  editing either file recompiles it through `@external_resource`.

  A skill's `description` goes into the server instructions and into the
  `guide` tool's own description; its body is only sent when asked for -- the
  same split a skill-aware agent makes between the skill list it always sees
  and the file it loads when one applies. The tool description matters because
  not every client puts the instructions into its prompt; every client shows
  the tools.

  Each guide is classified by the toolsets that use it. The combined server
  advertises and serves all guides when the caller has the `guide` grant.
  """

  alias FastestMCP.Tools.Result

  @skills_root Path.expand("../../../../../skills", __DIR__)
  @pattern Path.join(@skills_root, "*/*/SKILL.md")
  @paths @pattern |> Path.wildcard() |> Enum.sort()
  @companions Enum.map(@paths, &Path.join(Path.dirname(&1), "MCP.md"))

  for path <- @paths ++ @companions, do: @external_resource(path)

  @guides Map.new(@paths, fn path ->
            source = File.read!(path)

            [_empty, frontmatter, _cli_body] =
              String.split(source, ~r/^---\s*$/m, parts: 3)

            fields =
              frontmatter
              |> String.split("\n", trim: true)
              |> Map.new(fn line ->
                [key, value] = String.split(line, ":", parts: 2)
                {String.trim(key), String.trim(value)}
              end)

            name = Map.fetch!(fields, "name")
            companion = Path.join(Path.dirname(path), "MCP.md")

            body =
              case File.read(companion) do
                {:ok, body} ->
                  String.trim(body)

                {:error, reason} ->
                  raise ArgumentError,
                        "guide #{name} requires an MCP-native companion at #{companion}: " <>
                          to_string(:file.format_error(reason))
              end

            {name,
             %{
               name: name,
               bundle: path |> Path.dirname() |> Path.dirname() |> Path.basename(),
               description: Map.fetch!(fields, "description"),
               body: body
             }}
          end)

  # Workflow categories for each guide. They do not restrict discovery or access.
  @guide_toolsets %{
    "habit-lifecycle" => [:architect, :pm, :dev],
    "rinto-spec-workflow" => [:architect, :pm],
    "rinto-requirements" => [:architect, :pm],
    "rinto-document-authoring" => [:architect, :pm],
    "rinto-code-reference" => [:architect],
    "rinto-task-execution" => [:dev],
    "rinto-task-cancellation" => [:pm, :dev]
  }

  @names @guides |> Map.keys() |> Enum.sort()

  @doc false
  def __mix_recompile__?, do: @pattern |> Path.wildcard() |> Enum.sort() != @paths

  @doc "Every guide served by the combined server, sorted."
  @spec all_names() :: [String.t()]
  def all_names, do: @names

  @doc "Guide names in a workflow category, sorted."
  @spec names(atom()) :: [String.t()]
  def names(toolset) do
    Enum.filter(@names, &(toolset in Map.fetch!(@guide_toolsets, &1)))
  end

  @doc "The server instructions: what this server is, and its guides by when to read them."
  @spec instructions() :: String.t()
  def instructions do
    """
    Rinto keeps a team's requirements, tasks and documents. These tools read and \
    change them as the actor the caller's token names.

    Use `actor_list` to discover actors before assigning tasks. Actor discovery \
    does not change the caller's identity.

    Draft edits publish against the base revision actually read; formal edits save only the caller's working copy. Only the installation owner may publish selected formal proposals.

    Draft books (worksets) are independent of projects and use the existing `workset_*` tools. \
    They organize temporary documents around a purpose for people and agents, starting with status `open`. At the user's \
    direction, use `workset_update` to mark `completed` or reopen with `open`; \
    completion permits editing, while archiving separately makes notes read-only. \
    Their Markdown notes \
    are saved directly with history; they are not ordinary documents and do not \
    require proposals, adoption or a topic. Find the collection with \
    `workset_list`, which defaults to open worksets; use `status=completed` for finished \
    worksets or `status=all` for both statuses. The `archived` filter independently \
    selects unarchived or archived worksets. Read its directory with `workset_show`, then read the notes you \
    need with `workset_document_show`. Pass the version you read as `base_version` \
    to `workset_document_update`; if it is stale, reread and reconcile. Workset \
    content and the decision to plan, review, correct or verify belong to the user \
    and their external agent; these tools never execute that work themselves.

    Each workset has a `meta` JSON value, returned by `workset_list` and `workset_show`. \
    Store stable selection context there, such as repository, branch, task references \
    or purpose, so later sessions can match their context to an existing workset. \
    Inspect candidates' meta before choosing; if multiple worksets match, ask the user. \
    Meta defaults to `{}` and has no prescribed keys. Set it with `workset_create` or \
    `workset_update`: supplying meta replaces the whole value, omitting it preserves \
    the current value, and null clears it. The server stores this context but does \
    not itself select a workset or start work.

    Sketchbook is a view of a draft book document, not a separate MCP resource. Use \
    `workset_document_create` or `workset_document_update` to save Markdown with \
    one closed, top-level HTML fence per design, starting with `` ```html title="Design name" ``. \
    Use self-contained HTML/CSS/JS. Designs are not saved document revisions: each \
    revision snapshots the entire document. MCP saves the source without running it; \
    a person opens the current document in PMO and clicks a design when the isolated \
    preview site is configured.

    Cite a draft book with `[title](rinto://draft_book/<id>)`, using the id returned by \
    its tools. This reference opens the book, not a specific design. For a browser \
    handoff, use the PMO frontend address with `/worksets/<id>/documents/<document_id>` \
    and tell the reader which design to click. Links do not grant access or \
    execute a design. Archived books remain readable through their links.

    Before following any of the workflows below, call `guide` with its name and \
    follow what it says. The guides carry the rules the tool descriptions do not: \
    when to claim, how to report, how authoring distinguishes draft publication from a formal working copy.

    This server registers every tool from every toolset. Your credential decides which tools you can \
    discover and call. If granted the `guide` tool, these are the guides it can read:

    #{listing()}
    """
  end

  @doc false
  def register(server) do
    FastestMCP.add_tool(
      server,
      "guide",
      &guide/2,
      title: "Read a workflow guide",
      description:
        "Returns the full text of one workflow guide. Read the one that fits before " <>
          "starting that work. This server's guides are:\n\n" <> listing(),
      input_schema: %{
        "type" => "object",
        "properties" => %{"name" => %{"type" => "string", "enum" => @names}},
        "required" => ["name"],
        "additionalProperties" => false
      },
      annotations: %{readOnlyHint: true, idempotentHint: true}
    )
  end

  @doc false
  def guide(%{"name" => name}, _ctx) do
    case Map.fetch(@guides, name) do
      {:ok, %{body: body}} ->
        body

      :error ->
        Result.new(
          "no guide named #{name} is offered by this server; it has #{Enum.join(@names, ", ")}",
          is_error: true
        )
    end
  end

  defp listing do
    Enum.map_join(@names, "\n", &"- #{&1}: #{Map.fetch!(@guides, &1).description}")
  end
end
