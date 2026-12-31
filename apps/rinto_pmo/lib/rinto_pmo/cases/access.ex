defmodule RintoPMO.Cases.Access do
  @moduledoc false

  alias RintoPMO.Actors.Actor

  @enforce_keys [:actor, :surface]
  defstruct [:actor, :surface, :caller, keys: MapSet.new()]

  def web(%Actor{kind: :human} = actor), do: %__MODULE__{actor: actor, surface: :web}

  def mcp(%Actor{} = actor, keys, caller \\ nil),
    do: %__MODULE__{actor: actor, surface: :mcp, caller: caller, keys: MapSet.new(keys)}

  def human?(%__MODULE__{actor: %Actor{kind: :human}, surface: :web}), do: true
  def human?(_), do: false

  def allows?(%__MODULE__{surface: :web} = access, _key), do: human?(access)
  def allows?(%__MODULE__{surface: :mcp, keys: keys}, key), do: MapSet.member?(keys, key)

  def detail?(access, kind) when kind in [:case, :fact, :habit] do
    allows?(access, "tool:#{kind}-show") or
      allows?(access, "resource_template:rinto://#{kind}/{id}")
  end

  # Option A (2026-12-23): tool:{fact|habit}-list_candidates are retired in r8.6+;
  # MCP pending-only Fact/Habit visibility for Case linking and reverse lookup uses D.
  def candidate?(access, type) when type in [:fact, :habit], do: detail?(access, type)
end
