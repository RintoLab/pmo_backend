defmodule RintoPMOWeb.MCP.Schema do
  @moduledoc """
  Small builders for tool input schemas.

  The schemas are the only description a model gets of a tool's arguments
  before calling it, so enums, ranges and `additionalProperties: false` are
  written here rather than checked in the handler. A tool that would have to
  refuse an argument gets it refused by the MCP layer first, the same way the
  REST API refuses a bad parameter before the controller runs.
  """

  @doc "An object schema with no properties beyond the ones given."
  @spec object(map(), [String.t()]) :: map()
  def object(properties, required \\ []) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end

  @doc "A string argument."
  @spec string(String.t()) :: map()
  def string(description), do: %{"type" => "string", "description" => description}

  @doc "A UUID argument, described rather than format-checked."
  @spec uuid(String.t()) :: map()
  def uuid(description), do: string(description)

  @doc """
  A date argument.

  A plain string rather than a format assertion: the contexts already refuse a
  date they cannot read, and their wording names the field.
  """
  @spec date(String.t()) :: map()
  def date(description), do: string(description)

  @doc "A boolean argument, with an optional default."
  @spec boolean(String.t(), boolean() | nil) :: map()
  def boolean(description, default \\ false) do
    %{"type" => "boolean", "description" => description}
    |> put_option("default", default)
  end

  @doc "An integer argument with bounds."
  @spec integer(String.t(), keyword()) :: map()
  def integer(description, opts \\ []) do
    %{"type" => "integer", "description" => description}
    |> put_option("minimum", Keyword.get(opts, :minimum))
    |> put_option("maximum", Keyword.get(opts, :maximum))
  end

  @doc "One of a fixed set of string values."
  @spec enum(String.t(), [String.t()]) :: map()
  def enum(description, values) do
    %{"type" => "string", "description" => description, "enum" => Enum.sort(values)}
  end

  @doc "An array of a single item schema."
  @spec array(String.t(), map(), keyword()) :: map()
  def array(description, items, opts \\ []) do
    %{"type" => "array", "description" => description, "items" => items}
    |> put_option("minItems", Keyword.get(opts, :min_items))
    |> put_option("maxItems", Keyword.get(opts, :max_items))
  end

  @doc "A nullable variant of a schema, as the API's optional fields are nullable."
  @spec nullable(map()) :: map()
  def nullable(%{"type" => type} = schema) when is_binary(type) do
    Map.put(schema, "type", [type, "null"])
  end

  defp put_option(map, _key, nil), do: map
  defp put_option(map, key, value), do: Map.put(map, key, value)
end
