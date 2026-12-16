defmodule RintoPMO.Knowledge.Habits do
  @moduledoc """
  Personal preferences. Formal reads only return the confirmed, unarchived
  revision; candidates are reviewed separately. The actor is audit metadata,
  not an owner. Applies-to is optional free text.
  """

  alias RintoPMO.Knowledge.{FactReads, Labels, RevisionWrites}

  def list(filters \\ %{}), do: FactReads.list(:habit, filters)
  def search(%{q: _query} = filters), do: list(filters)
  def show(input), do: FactReads.show(:habit, input)
  def mcp_show(input), do: FactReads.show(:habit, input, :mcp)
  def list_candidates(filters \\ %{}), do: FactReads.list_candidates(:habit, filters)
  def approval(input), do: FactReads.approval(:habit, input)

  def register(attrs, audit), do: RevisionWrites.register(:habit, attrs, audit)
  def propose(attrs, audit), do: RevisionWrites.propose(:habit, attrs, audit)
  def confirm(attrs, audit), do: RevisionWrites.confirm(:habit, attrs, audit)
  def reject(attrs, audit), do: RevisionWrites.reject(:habit, attrs, audit)
  def archive(attrs, audit), do: RevisionWrites.archive(:habit, attrs, audit)

  @doc false
  @spec request_exploration(map(), map()) ::
          {:ok, map()} | {:error, term()} | {:error, :validation_error, map()}
  def request_exploration(attrs, audit),
    do: RevisionWrites.request_exploration(:habit, attrs, audit)

  def list_labels(id), do: Labels.list_for(:habit, id)
  def bind_label(id, selector, audit), do: Labels.bind(:habit, id, selector, audit)
  def unbind_label(id, label_id, audit), do: Labels.unbind(:habit, id, label_id, audit)
end
