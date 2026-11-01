defmodule RintoPMOWeb.MCP.Guides do
  @moduledoc """
  The repository's skills, served as the `guide` tool.

  `skills/<bundle>/<skill>/SKILL.md` stays the only source: the files are read
  when this module compiles, the way the CLI's build embeds them, so a release
  carries the guides that describe its own tools and needs nothing installed
  beside it. Adding or removing a skill recompiles this module
  (`__mix_recompile__?/0`); editing one recompiles it through
  `@external_resource`.

  A skill's `description` goes into the server instructions and its body is
  only sent when asked for -- the same split a skill-aware agent makes between
  the skill list it always sees and the file it loads when one applies.

  The guides are written for the CLI. Each one is served behind a short table
  of which tool stands for which command, rather than as a rewritten copy: a
  second copy of every guide would be the drift the single source exists to
  prevent.
  """

  alias FastestMCP.Tools.Result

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

  @names @guides |> Map.keys() |> Enum.sort()

  @doc false
  def __mix_recompile__?, do: @pattern |> Path.wildcard() |> Enum.sort() != @paths

  @tools """
  This guide was written for the `rinto-pmo` CLI. Over MCP, call these tools instead:

  | CLI | Tool |
  |---|---|
  | `rinto-pmo task list [<project-slug>] [--status ...] [--assignee-id ...] ...` | `task_list` |
  | `rinto-pmo task show <task-id>` | `task_show` |
  | `rinto-pmo task claim <task-id>` | `task_claim` |
  | `rinto-pmo task start <task-id>` | `task_start` |
  | `rinto-pmo task complete <task-id> [--actual-minutes N]` | `task_complete` |
  | `rinto-pmo task release <task-id>` | `task_release` |
  | `rinto-pmo doc show <document-id> [--working] [--with-block-ids]` | `doc_show` |
  | `rinto-pmo doc propose <document-id> ...` | `doc_propose` |

  Flags become arguments of the same name in snake_case. A body is passed as the
  `body` argument directly: the advice to write it to a file first is about shell
  quoting, which a tool argument does not go through. A command with no tool here
  is not available over MCP yet; say so rather than working around it.
  """

  @doc "Every guide's name."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "The server instructions: what this server is, and the guides by when to read them."
  @spec instructions() :: String.t()
  def instructions do
    listing = Enum.map_join(@names, "\n", &"- #{&1}: #{@guides[&1].description}")

    """
    Rinto keeps a team's requirements, tasks and documents. These tools read and \
    change them as the caller's token allows.

    Before following any of the workflows below, call `guide` with its name and \
    follow what it says. The guides carry the rules the tool descriptions do not: \
    when to claim, how to report, why document changes are proposals that a \
    person reviews.

    #{listing}
    """
  end

  @doc false
  def register(server) do
    FastestMCP.add_tool(server, "guide", &__MODULE__.guide/2,
      title: "Read a workflow guide",
      description:
        "Returns the full text of one workflow guide. The server instructions list them " <>
          "and say when each applies; read the one that fits before starting that work.",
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
      {:ok, guide} ->
        @tools <> "\n---\n\n" <> guide.body

      :error ->
        Result.new("no guide is named #{name}; the names are #{Enum.join(@names, ", ")}",
          is_error: true
        )
    end
  end
end
