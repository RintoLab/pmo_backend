defmodule RintoPMOWeb.MCP.Capabilities do
  @moduledoc "MCP publication, canonical grant checks and the web management catalog."

  alias FastestMCP.Components.{Prompt, Resource, ResourceTemplate, Tool}
  alias RintoPMOWeb.MCP.Servers

  alias RintoPMO.MCPCredentials.Grants

  @requirement_grants Map.new(
                        ~w(list create update transition set_estimate),
                        &{"requirement-" <> &1, "tool:requirement_" <> &1}
                      )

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
          &Enum.filter(&1, fn component -> protocol_key(component) in published end)
        )
    end)
  end

  @doc "Filters already-published business components by the current credential grant."
  def filter(component, %{context: context}) do
    if granted?(component, context), do: component
  end

  @doc "Checks a dependent tool in the current runtime registry using the caller's grants."
  @spec tool_available?(FastestMCP.Context.t(), String.t()) :: boolean()
  def tool_available?(%{server: %{tools: tools}} = context, name) do
    Enum.any?(tools, fn tool ->
      tool.name == name and visible?(tool) and granted?(tool, context)
    end)
  end

  @doc "Checks a dependent resource template in the current runtime registry using the caller's grants."
  @spec resource_template_available?(FastestMCP.Context.t(), String.t()) :: boolean()
  def resource_template_available?(
        %{server: %{resource_templates: templates}} = context,
        uri_template
      ) do
    Enum.any?(templates, fn template ->
      template.uri_template == uri_template and visible?(template) and granted?(template, context)
    end)
  end

  defp granted?(component, context) do
    key = grant_key(component)

    is_binary(key) and
      (key in context.capabilities or
         (not is_nil(legacy_of(key)) and legacy_of(key) in context.capabilities))
  end

  @doc "Returns the historical stored grant for one of the seven canonical draft-book keys."
  @spec legacy_of(term()) :: String.t() | nil
  defdelegate legacy_of(key), to: Grants

  @doc "Projects stored capabilities without altering the credential or consulting the deadline."
  @spec canonical_keys([String.t()]) :: [String.t()]
  def canonical_keys(keys), do: Grants.canonical(keys)

  @doc "Normalizes legacy management inputs only while issuance compatibility is open."
  @spec canonicalize(term()) :: {term(), [String.t()]}
  def canonicalize(keys) when is_list(keys) do
    if legacy_issuance_open?() do
      replaced = keys |> Enum.filter(&Grants.legacy?/1) |> Grants.canonical()

      {canonical_keys(keys), replaced}
    else
      {keys, []}
    end
  end

  def canonicalize(value), do: {value, []}

  defp legacy_issuance_open? do
    case Application.get_env(:rinto_pmo, :mcp_legacy_key_issuance_until) do
      %DateTime{} = until -> DateTime.compare(DateTime.utc_now(), until) == :lt
      nil -> false
    end
  end

  @doc "Do not advertise component families the credential cannot use."
  def describe_registry(%{method: method, context: %{server: server}} = operation, next)
      when method in ["initialize", "server/discover"] do
    with {:ok, done} <- next.(operation) do
      empty =
        for {kind, components} <- [
              {"tools", server.tools},
              {"resources", server.resources ++ server.resource_templates},
              {"prompts", server.prompts}
            ],
            not Enum.any?(components, &(visible?(&1) and filter(&1, operation) != nil)),
            do: kind

      # PMO publishes read-only resource templates, not subscription/change feeds.
      capabilities =
        Map.update!(done.result, "capabilities", fn capabilities ->
          capabilities
          |> Map.replace("resources", %{})
          |> Map.drop(empty)
        end)

      {:ok, %{done | result: capabilities}}
    end
  end

  def describe_registry(%{method: "subscriptions/listen"} = operation, next) do
    operation
    |> next.()
    |> FastestMCP.Middleware.map_result(fn profile ->
      %{profile | resource_uris: [], capabilities: Map.delete(profile.capabilities, "resources")}
    end)
  end

  def describe_registry(operation, next), do: next.(operation)

  @doc "Returns grantable capabilities from the same registration used by the combined server."
  def catalog(server \\ Servers.All.server([])) do
    %{
      tools: entries(server.tools),
      resources: entries(server.resources),
      resource_templates: entries(server.resource_templates),
      prompts: entries(server.prompts)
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

  defp entries(components) do
    components
    |> Enum.filter(&visible?/1)
    |> Enum.map(fn component ->
      %{
        key: grant_key(component),
        kind: kind(component),
        name: display_name(component),
        description: component.description || "",
        aliases: []
      }
    end)
    |> Enum.sort_by(& &1.key)
  end

  defp visible?(component), do: component.enabled and :model in component.visibility

  # Other historical grant keys remain unchanged and do not publish aliases.
  defp grant_key(%Tool{name: "attachment-get_download_url"}),
    do: "tool:attachment_download_url"

  defp grant_key(%Tool{name: "requirement-bind_multica_issue"}),
    do: "tool:bind_requirement_issue"

  defp grant_key(%Tool{name: name}) when is_map_key(@requirement_grants, name),
    do: Map.fetch!(@requirement_grants, name)

  # Protocol names can change without invalidating grants on existing credentials.
  defp grant_key(%Prompt{name: "skill-prepare"}),
    do: "prompt:prepare_skill"

  defp grant_key(%Prompt{name: "requirement-estimate"}),
    do: "prompt:planning-estimate_requirement"

  defp grant_key(component), do: protocol_key(component)

  defp protocol_key(%Tool{name: name}), do: "tool:" <> name
  defp protocol_key(%Prompt{name: name}), do: "prompt:" <> name
  defp protocol_key(%Resource{uri: uri}), do: "resource:" <> uri

  defp protocol_key(%ResourceTemplate{uri_template: template}),
    do: "resource_template:" <> template

  defp protocol_key(_component), do: nil

  defp kind(%Tool{}), do: "tool"
  defp kind(%Prompt{}), do: "prompt"
  defp kind(%Resource{}), do: "resource"
  defp kind(%ResourceTemplate{}), do: "resource_template"

  defp display_name(%Tool{name: name}), do: name
  defp display_name(%Prompt{name: name}), do: name
  defp display_name(%Resource{} = resource), do: resource.name || resource.uri
  defp display_name(%ResourceTemplate{} = template), do: template.name || template.uri_template
end
