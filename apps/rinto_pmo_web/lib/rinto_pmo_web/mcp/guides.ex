defmodule RintoPMOWeb.MCP.Guides do
  @moduledoc """
  The repository's skills, served as the `guide` tool.

  `skills/<bundle>/<skill>/SKILL.md` stays the only source: the files are read
  when this module compiles, the way the CLI's build embeds them, so a release
  carries the guides that describe its own tools and needs nothing installed
  beside it. Adding or removing a skill recompiles this module
  (`__mix_recompile__?/0`); editing one recompiles it through
  `@external_resource`.

  A skill's `description` goes into the server instructions and into the
  `guide` tool's own description; its body is only sent when asked for -- the
  same split a skill-aware agent makes between the skill list it always sees
  and the file it loads when one applies. The tool description matters because
  not every client puts the instructions into its prompt; every client shows
  the tools.

  Each guide belongs to the toolsets that use it, so a server lists only its
  own. The guides are written for the CLI, and each one is served behind a
  table of which tool stands for which command, limited to the tools this
  server actually has: a second copy of every guide would be the drift the
  single source exists to prevent.
  """

  alias FastestMCP.Tools.Result
  alias RintoPMOWeb.MCP.Toolsets

  @skills_root Path.expand("../../../../../skills", __DIR__)
  @pattern Path.join(@skills_root, "*/*/SKILL.md")
  @paths @pattern |> Path.wildcard() |> Enum.sort()

  for path <- @paths, do: @external_resource(path)

  @guides Map.new(@paths, fn path ->
            source = File.read!(path)

            [_empty, frontmatter, body] =
              String.split(source, ~r/^---\s*$/m, parts: 3)

            fields =
              frontmatter
              |> String.split("\n", trim: true)
              |> Map.new(fn line ->
                [key, value] = String.split(line, ":", parts: 2)
                {String.trim(key), String.trim(value)}
              end)

            name = Map.fetch!(fields, "name")

            {name,
             %{
               name: name,
               bundle: path |> Path.dirname() |> Path.dirname() |> Path.basename(),
               description: Map.fetch!(fields, "description"),
               body: String.trim(body)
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

  # Every command the guides talk about, and the tool that stands for it. The
  # ones with no tool say what replaces them, or that there is no way to do it
  # over MCP -- the point of the table is that a model does not have to guess
  # whether a command it read about exists here.
  @commands [
    %{command: "doc list <flags>", tool: "doc_list"},
    %{command: "doc show <document-id> [--working] [--with-block-ids]", tool: "doc_show"},
    %{command: "doc create --title T --body B [--kind K] ...", tool: "doc_create"},
    %{
      command: "doc classify <document-id> [--kind K] [--requirement-id ID]",
      tool: "doc_classify"
    },
    %{command: "doc propose <document-id> --base-revision-id ID ...", tool: "doc_propose"},
    %{command: "doc proposals <document-id> [--mine] [--status S]", tool: "doc_proposals"},
    %{command: "doc proposal <document-id> <proposal-id>", tool: "doc_proposal"},
    %{
      command: "doc annotations <document-id> [--block B] [--unconfirmed]",
      tool: "doc_annotations"
    },
    %{command: "doc annotation <document-id> <annotation-id>", tool: "doc_annotation"},
    %{
      command: "doc annotation-reply <document-id> <annotation-id> --body B",
      tool: "doc_annotation_reply"
    },
    %{command: "doc annotate <document-id> --body B [--block B]", tool: "doc_annotate"},
    %{command: "doc backlinks <document-id>", tool: "doc_backlinks"},
    %{command: "doc contentions <document-id>", tool: "doc_contentions"},
    %{command: "project list", tool: "project_list"},
    %{command: "project show <project-slug>", tool: "project_show"},
    %{command: "requirement list [--project SLUG] [--parent-id P]", tool: "requirement_list"},
    %{command: "requirement show <requirement-id>", tool: "requirement_show"},
    %{
      command: "requirement create --title T (--project S | --parent-id P)",
      tool: "requirement_create"
    },
    %{
      command: "requirement update <requirement-id> [--title T] [--priority P] [--status S]",
      tool: "requirement_update"
    },
    %{command: "requirement estimate <requirement-id>... [--wait]", tool: "requirement_estimate"},
    %{
      command: "requirement estimate ... --wait",
      tool: nil,
      needs: ["requirement_estimate", "job_show"],
      replacement: "`job_show` with `wait_seconds` until the job is not running"
    },
    %{
      command: "requirement prioritize <requirement-id> [--wait]",
      tool: "requirement_prioritize"
    },
    %{
      command: "requirement prioritize ... --wait",
      tool: nil,
      needs: ["requirement_prioritize", "job_show"],
      replacement: "`job_show` with `wait_seconds` until the job is not running"
    },
    %{command: "task list [<project-slug>] [--status S] [--mine] ...", tool: "task_list"},
    %{command: "task show <task-id>", tool: "task_show"},
    %{command: "task stats <project-slug>", tool: "task_stats"},
    %{command: "task create <project-slug> --input FILE", tool: "task_create"},
    %{command: "task update <task-id> --input FILE", tool: "task_update"},
    %{command: "task sync <document-id> --input FILE", tool: "task_sync"},
    %{command: "task assign <task-id> --actor-id ID", tool: "task_assign"},
    %{command: "task claim <task-id>", tool: "task_claim"},
    %{command: "task release <task-id>", tool: "task_release"},
    %{command: "task start <task-id>", tool: "task_start"},
    %{command: "task complete <task-id> [--actual-minutes N]", tool: "task_complete"},
    %{command: "task cancel <task-id>", tool: "task_cancel"},
    %{command: "task reopen <task-id>", tool: "task_reopen"},
    %{command: "task delete <task-id>", tool: "task_delete"},
    %{command: "task schema", tool: nil, replacement: "the write tool's own input schema"},
    %{
      command: "repo checkout <project-slug>/<repo-name>",
      tool: nil,
      replacement: "`project_show` for the repository URL, then clone it with git"
    },
    %{
      command: "config init",
      tool: nil,
      replacement: "the client's MCP connection configuration"
    },
    %{
      command: "config show",
      tool: nil,
      replacement: "the client's MCP connection configuration"
    },
    %{command: "skill list", tool: nil, replacement: "`guide` and the server instructions"},
    %{command: "skill install", tool: nil, replacement: "`guide` and the server instructions"},
    %{command: "skill sync", tool: nil, replacement: "`guide` and the server instructions"},
    %{command: "<any command> --help", tool: nil, replacement: "the tool's own input schema"},
    %{command: "schedule [--from D] [--to D]", tool: "schedule"},
    %{command: "history [--from D] [--to D] [--project-id ID]", tool: "history"},
    %{command: "calibration [--from D] [--to D] [--project-id ID]", tool: "calibration"},
    %{command: "search <query> --type T [--project-id ID] ...", tool: "search"},
    %{
      command: "update",
      tool: nil,
      replacement: "nothing to do: a deployed server is what the next connection gets"
    }
  ]

  @doc false
  def __mix_recompile__?, do: @pattern |> Path.wildcard() |> Enum.sort() != @paths

  @doc """
  The CLI-to-tool table, one entry per command.

  Public so a test can check that every command a skill names appears here,
  and that every tool it names exists on some server.
  """
  @spec commands() :: [map()]
  def commands, do: @commands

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

    Some tools write to a document: a new document, a note, or a change put up \
    for review. Name the topic with `topic_id` when the work belongs to one -- \
    a proposal must, and the others use it to sign the work as the topic's \
    rather than the caller's. A connection that already carries a topic header \
    is in that topic, and its `topic_id` may only repeat it.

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
      table(toolset) <> "\n---\n\n" <> Map.fetch!(@guides, name).body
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

  defp table(toolset) do
    rows =
      @commands
      |> Enum.filter(&visible?(&1, toolset))
      |> Enum.map_join("\n", &row/1)

    """
    This guide was written for the `rinto-pmo` CLI. Over MCP, call these tools instead:

    | CLI | Tool |
    |---|---|
    #{rows}

    Flags become arguments of the same name in snake_case. A body is passed as the \
    `body` argument directly: the advice to write it to a file first is about shell \
    quoting, which a tool argument does not go through. The prose below describes how \
    the CLI behaves; where the table replaces a command, the replacement is what applies \
    here.

    Commands that map to a tool this server does not offer are not listed -- \
    `/mcp/all` has every tool. A row whose tool column is a replacement rather \
    than a tool name means the command cannot be run here: do what the row says \
    instead. A row that says there is no MCP tool is work this channel cannot do; \
    say so, rather than working around it.
    """
  end

  # A replacement that relies on tools (`needs`) is only shown where every one
  # of them exists, read from `Toolsets` rather than restated here; a
  # replacement that describes the client or the deployment is shown everywhere.
  defp visible?(%{tool: nil, needs: tools}, toolset),
    do: Enum.all?(tools, &Toolsets.includes?(toolset, &1))

  defp visible?(%{tool: nil}, _toolset), do: true
  defp visible?(%{tool: tool}, toolset), do: Toolsets.includes?(toolset, tool)

  defp row(%{tool: nil, command: command, replacement: replacement}),
    do: "| `rinto-pmo #{command}` | #{replacement} |"

  defp row(%{tool: tool, command: command}),
    do: "| `rinto-pmo #{command}` | `#{tool}` |"
end
