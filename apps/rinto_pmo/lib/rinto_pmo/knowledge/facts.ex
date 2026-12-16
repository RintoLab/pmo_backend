defmodule RintoPMO.Knowledge.Facts do
  @moduledoc "Objective facts and their revision/approval lifecycle."

  alias RintoPMO.Knowledge.{FactIndex, FactReads, Labels, RevisionWrites}

  def list(filters \\ %{}), do: FactReads.list(:fact, filters)
  def show(input), do: FactReads.show(:fact, input)
  def mcp_show(input), do: FactReads.show(:fact, input, :mcp)
  def list_candidates(filters \\ %{}), do: FactReads.list_candidates(:fact, filters)
  def approval(input), do: FactReads.approval(:fact, input)
  defdelegate management_list(filters), to: FactReads
  defdelegate management_show(input), to: FactReads

  def register(attrs, audit), do: RevisionWrites.register(:fact, attrs, audit)
  def propose(attrs, audit), do: RevisionWrites.propose(:fact, attrs, audit)
  def confirm(attrs, audit), do: RevisionWrites.confirm(:fact, attrs, audit)
  def reject(attrs, audit), do: RevisionWrites.reject(:fact, attrs, audit)
  def archive(attrs, audit), do: RevisionWrites.archive(:fact, attrs, audit)
  def retry_embedding(attrs), do: RevisionWrites.retry_embedding(:fact, attrs)
  defdelegate request_exploration(attrs, audit), to: RevisionWrites
  defdelegate complete_exploration(attrs, audit), to: RevisionWrites

  def search(%{q: query, limit: limit, label_id: label_id}),
    do: FactIndex.search(label_id, query, limit)

  def list_labels(id), do: Labels.list_for(:fact, id)
  def bind_label(id, selector, audit), do: Labels.bind(:fact, id, selector, audit)
  def unbind_label(id, label_id, audit), do: Labels.unbind(:fact, id, label_id, audit)
end
