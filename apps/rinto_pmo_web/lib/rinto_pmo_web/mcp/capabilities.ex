defmodule RintoPMOWeb.MCP.Capabilities do
  @moduledoc "MCP publication, canonical grant checks and the web management catalog."

  alias FastestMCP.Components.{Prompt, Resource, ResourceTemplate, Tool}
  alias RintoPMOWeb.MCP.{ReviewTools, Servers}

  @doc "Keeps only explicitly published identities in the server's runtime registry."
  @spec publish(FastestMCP.Server.t(), [String.t()]) :: FastestMCP.Server.t()
  def publish(server, identities) do
    published = MapSet.new(identities)

    # A provider can resolve components outside the static registry; it must not
    # bypass explicit publication. The combined server uses direct registrations.
    Enum.reduce([:tools, :resources, :resource_templates, :prompts], %{server | providers: []}, fn
      family, acc ->
        Map.update!(
          acc,
          family,
          &Enum.filter(&1, fn component -> key(component, %{}) in published end)
        )
    end)
  end

  @doc "Filters already-published business components by the current credential grant."
  def filter(component, %{context: context}, aliases) do
    with key when is_binary(key) <- key(component, aliases),
         true <- key in context.capabilities do
      component
    else
      _hidden -> nil
    end
  end

  @doc "Do not advertise component families the credential cannot use."
  def describe_registry(%{method: method, context: %{server: server}} = operation, next, aliases)
      when method in ["initialize", "server/discover"] do
    with {:ok, done} <- next.(operation) do
      empty =
        for {kind, components} <- [
              {"tools", server.tools},
              {"resources", server.resources ++ server.resource_templates},
              {"prompts", server.prompts}
            ],
            not Enum.any?(components, &(visible?(&1) and filter(&1, operation, aliases) != nil)),
            do: kind

      {:ok, %{done | result: Map.update!(done.result, "capabilities", &Map.drop(&1, empty))}}
    end
  end

  def describe_registry(operation, next, _aliases), do: next.(operation)

  @doc "Returns grantable capabilities from the same registration used by the combined server."
  def catalog(server \\ Servers.All.server([])) do
    aliases = ReviewTools.aliases()
    tools = Enum.filter(server.tools, &visible?/1)
    names = MapSet.new(tools, & &1.name)
    published_aliases = Map.filter(aliases, fn {name, _canonical} -> name in names end)

    %{
      tools:
        tools
        |> Enum.reject(&Map.has_key?(aliases, &1.name))
        |> entries(published_aliases),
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
    |> Enum.filter(&visible?/1)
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

  defp visible?(component), do: component.enabled and :model in component.visibility

  defp key(%Tool{name: name}, aliases), do: "tool:" <> Map.get(aliases, name, name)
  defp key(%Prompt{name: name}, _aliases), do: "prompt:" <> name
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
