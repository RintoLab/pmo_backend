defmodule RintoPMOWeb.MCP.PropertyTools do
  @moduledoc false

  alias FastestMCP.Tools.Result
  alias RintoPMO.Properties
  alias RintoPMO.Properties.Input
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @id Schema.uuid("Property UUID")
  @name Schema.string(
          "Property name (max 4096 UTF-8 bytes raw; 1..128 after trimming and PostgreSQL lower)"
        )
  @option Schema.object(
            %{
              "id" => Schema.uuid("Existing label UUID; omit for new values"),
              "value" =>
                Schema.string(
                  "Option value (max 4096 UTF-8 bytes raw; 1..256 after trimming and PostgreSQL lower)"
                )
            },
            ["value"]
          )

  def register(server) do
    Tool.register(server, [
      Tool.new("property-list", &list/2,
        description:
          "Read complete definitions including empty keys and versions. Missing ID: not_found. A mismatched name returns an empty list.",
        input_schema: Schema.object(%{"property_id" => @id, "name" => Schema.nullable(@name)}),
        annotations: Tool.read_only()
      ),
      Tool.new("property-write", &write/2,
        description:
          "Create a named key, or update by property_id and expected_lock_version with name and/or options. " <>
            "Include each existing option ID exactly once when sending options. No deletion. Renames affect all references. " <>
            "Updates return only submitted fields plus identity, type and version. Conflicts never disclose definitions.",
        input_schema:
          Schema.object(
            %{
              "action" => Schema.enum("Create or update", ~w(create update)),
              "property_id" => @id,
              "expected_lock_version" => Schema.integer("Required for update", minimum: 1),
              "name" => @name,
              "value_type" => Schema.enum("Creation only", ["multi_select"]),
              "options" => Schema.array("All options in display order", @option)
            },
            ["action"]
          ),
        annotations: %{readOnlyHint: false, destructiveHint: true, idempotentHint: false}
      )
    ])
  end

  defp list(args, _ctx) do
    Reply.run(fn ->
      with {:ok, properties} <- Properties.list(args), do: {:ok, %{properties: properties}}
    end)
  end

  defp write(args, ctx) do
    audit = %{actor_id: Caller.actor(ctx).id, channel: "mcp"}

    case execute(args, audit) do
      {:ok, property} ->
        project(property, args)

      {:error, {:property_version_conflict, key}} ->
        refusal(%{
          code: :property_version_conflict,
          property_id: key.id,
          current_lock_version: key.lock_version
        })

      {:error, code} ->
        refusal(%{code: code})
    end
  end

  defp execute(%{"action" => "create"} = args, audit),
    do: Properties.create_property(Map.delete(args, "action"), audit)

  defp execute(%{"action" => "update", "property_id" => raw} = args, audit) do
    case Input.uuid(raw) do
      {:ok, id} -> Properties.update_property(id, Map.drop(args, ~w(action property_id)), audit)
      :error -> {:error, :validation_error}
    end
  end

  defp execute(_, _), do: {:error, :validation_error}

  defp project(key, %{"action" => "create"}), do: %{property: key}
  defp project(key, %{"name" => _, "options" => _}), do: %{property: key}

  defp project(key, args) do
    field = if Map.has_key?(args, "name"), do: :name, else: :options
    Map.put(Map.take(key, [:value_type, :lock_version, field]), :property_id, key.id)
  end

  defp refusal(payload), do: Result.new(nil, structured_content: payload, is_error: true)
end
