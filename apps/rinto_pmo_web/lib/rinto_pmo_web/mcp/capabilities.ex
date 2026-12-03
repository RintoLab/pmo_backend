defmodule RintoPMOWeb.MCP.Capabilities do
  @moduledoc "Canonical grant keys and the web management view of the combined MCP registration."

  alias FastestMCP.Components.{Prompt, Resource, ResourceTemplate, Tool}
  alias RintoPMOWeb.MCP.{HabitPrompts, ReviewTools, Servers}

  @doc "Filters business components by grant; preserves authenticated, text-only RINTO-91 guidance."
  def filter(%Prompt{name: name} = prompt, %{context: %{auth: %{credential_id: _}}}, _aliases) do
    if HabitPrompts.guidance?(name), do: prompt
  end

  def filter(component, %{context: context}, aliases) do
    with key when is_binary(key) <- key(component, aliases),
         true <- key in context.capabilities do
      component
    else
      _hidden -> nil
    end
  end

  @doc "Do not advertise empty component families in the two protocol handshakes."
  def describe_registry(%{method: method, context: %{server: server}} = operation, next)
      when method in ["initialize", "server/discover"] do
    with {:ok, done} <- next.(operation) do
      empty =
        for {kind, []} <- [
              {"resources", server.resources ++ server.resource_templates},
              {"prompts", server.prompts}
            ],
            do: kind

      {:ok, %{done | result: Map.update!(done.result, "capabilities", &Map.drop(&1, empty))}}
    end
  end

  def describe_registry(operation, next), do: next.(operation)

  @doc "Returns grantable capabilities from the same registration used by the combined server."
  def catalog(server \\ Servers.All.server([])) do
    aliases = ReviewTools.aliases()

    %{
      tools:
        server.tools
        |> Enum.reject(&Map.has_key?(aliases, &1.name))
        |> entries(aliases),
      resources: entries(server.resources, %{}),
      resource_templates: entries(server.resource_templates, %{})
    }
  end

  @doc "Accepts only distinct canonical keys present in the current catalog."
  def validate(keys, catalog \\ catalog())

  def validate(keys, catalog) when is_list(keys) do
    grantable = catalog |> Map.values() |> List.flatten() |> MapSet.new(& &1.key)
    selected = MapSet.new(keys)

    if MapSet.size(selected) == length(keys) and MapSet.subset?(selected, grantable),
      do: :ok,
      else: {:error, :invalid_capability_keys}
  end

  def validate(_invalid, _catalog), do: {:error, :invalid_capability_keys}

  defp entries(components, aliases) do
    components
    |> Enum.filter(&(&1.enabled and :model in &1.visibility))
    |> Enum.map(fn component ->
      %{
        key: key(component, aliases),
        kind: kind(component),
        name: display_name(component),
        description: component.description || "",
        aliases:
          for({name, canonical} <- Enum.sort(aliases), canonical == component.name, do: name)
      }
    end)
    |> Enum.sort_by(& &1.key)
  end

  defp key(%Tool{name: name}, aliases), do: "tool:" <> Map.get(aliases, name, name)
  defp key(%Resource{uri: uri}, _aliases), do: "resource:" <> uri

  defp key(%ResourceTemplate{uri_template: template}, _aliases),
    do: "resource_template:" <> template

  defp key(_component, _aliases), do: nil

  defp kind(%Tool{}), do: "tool"
  defp kind(%Resource{}), do: "resource"
  defp kind(%ResourceTemplate{}), do: "resource_template"

  defp display_name(%Tool{name: name}), do: name
  defp display_name(%Resource{} = resource), do: resource.name || resource.uri
  defp display_name(%ResourceTemplate{} = template), do: template.name || template.uri_template
end
