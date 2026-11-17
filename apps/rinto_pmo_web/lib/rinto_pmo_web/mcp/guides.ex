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

  Each guide belongs to the toolsets that use it, so a server lists only its
  own. When a body references tools outside the current toolset, its response
  names those unavailable tools explicitly, using `Toolsets` as the authority.
  """

  alias FastestMCP.Tools.Result
  alias RintoPMOWeb.MCP.Toolsets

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

  # Which servers offer each guide. A new skill has to be placed here
  # explicitly: `fetch!` makes an untagged guide a compile error rather than a
  # guide no server can return.
  @guide_toolsets %{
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

  @doc "Every guide's name, whatever server returns it."
  @spec all_names() :: [String.t()]
  def all_names, do: @names

  @doc "The guides one server offers, sorted."
  @spec names(atom()) :: [String.t()]
  def names(:all), do: @names

  def names(toolset) do
    Enum.filter(@names, &(toolset in Map.fetch!(@guide_toolsets, &1)))
  end

  @doc "The server instructions: what this server is, and its guides by when to read them."
  @spec instructions(atom()) :: String.t()
  def instructions(toolset) do
    """
    Rinto keeps a team's requirements, tasks and documents. These tools read and \
    change them as the actor the caller's token names.

    Use `actor_list` to discover actors before assigning tasks. Actor discovery \
    does not change the caller's identity.

    #{topic_instructions(toolset)}

    Some tools write to a document: a new document, a note, or a change put up \
    for review. Name the topic with `topic_id` when the work belongs to one -- \
    a proposal must, and the others use it to sign the work as the topic's \
    rather than the caller's. A connection that already carries a topic header \
    is in that topic, and its `topic_id` may only repeat it; it cannot be switched \
    to another topic. A document proposal never bypasses human review.

    Worksets are independent of projects and use the separate `workset_*` tools. \
    They organize temporary documents around a purpose for people and agents, starting with status `open`. At the user's \
    direction, use `workset_update` to mark `completed` or reopen with `open`; \
    completion permits editing, while archiving separately makes notes read-only. \
    Their Markdown notes \
    are saved directly with history; they are not ordinary documents and do not \
    require proposals, adoption, a topic or Pi. Find the collection with \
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

    Cite a workset with `[title](rinto://workset/<id>)`, using the id returned by \
    its tools. This reference opens the workset; it does not expand all its notes \
    into a conversation. Archived worksets remain readable through their links.

    Before following any of the workflows below, call `guide` with its name and \
    follow what it says. The guides carry the rules the tool descriptions do not: \
    when to claim, how to report, why document changes are proposals that a \
    person reviews.

    This server offers #{offered(toolset)} and these guides:

    #{listing(toolset)}
    """
  end

  @doc false
  def register(server, toolset) do
    names = names(toolset)

    FastestMCP.add_tool(
      server,
      "guide",
      fn args, ctx -> guide(args, ctx, toolset) end,
      title: "Read a workflow guide",
      description:
        "Returns the full text of one workflow guide. Read the one that fits before " <>
          "starting that work. This server's guides are:\n\n" <> listing(toolset),
      input_schema: %{
        "type" => "object",
        "properties" => %{"name" => %{"type" => "string", "enum" => names}},
        "required" => ["name"],
        "additionalProperties" => false
      },
      annotations: %{readOnlyHint: true, idempotentHint: true}
    )
  end

  @doc false
  def guide(%{"name" => name}, _ctx, toolset) do
    if name in names(toolset) do
      body = Map.fetch!(@guides, name).body
      scope_notice(body, toolset) <> body
    else
      Result.new(
        "no guide named #{name} is offered by this server; it has #{Enum.join(names(toolset), ", ")}",
        is_error: true
      )
    end
  end

  defp listing(toolset) do
    Enum.map_join(names(toolset), "\n", &"- #{&1}: #{Map.fetch!(@guides, &1).description}")
  end

  defp offered(:all), do: "every tool from every toolset"
  defp offered(toolset), do: "the #{Toolsets.label(toolset)} tools"

  defp topic_instructions(toolset) do
    if Toolsets.includes?(toolset, "topic_create") do
      "Use `topic_create` with a title to create a cold topic attributed to the caller, " <>
        "without starting a model, sending a message or binding the connection. " <>
        "Pass the returned `topic.id` explicitly as `topic_id` for subsequent writes. " <>
        "A connection already bound to a topic must reuse that existing topic, not create another."
    else
      "This toolset cannot create topics; use an existing topic or a toolset that offers topic creation."
    end
  end

  defp scope_notice(body, toolset) do
    unavailable =
      ~r/`([^`\n]+)`/
      |> Regex.scan(body, capture: :all_but_first)
      |> Enum.flat_map(fn [code] ->
        ~r/\b[a-z][a-z0-9_]*\b/ |> Regex.scan(code) |> List.flatten()
      end)
      |> Enum.filter(&Toolsets.known?/1)
      |> Enum.uniq()
      |> Enum.reject(&Toolsets.includes?(toolset, &1))
      |> Enum.sort()

    unavailable_notice(unavailable, toolset)
  end

  defp unavailable_notice([], _toolset), do: ""

  defp unavailable_notice(tools, toolset) do
    """
    Toolset scope: #{Enum.map_join(tools, ", ", &"`#{&1}`")} mentioned in this guide \
    are unavailable in the #{Toolsets.label(toolset)} toolset. Do not call them on \
    this endpoint; use `/mcp/all` or a toolset that offers them. This notice does \
    not grant permission or bypass human review.

    ---

    """
  end
end
