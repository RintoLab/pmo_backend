defmodule RintoPMO.Cases do
  @moduledoc """
  Domain context for PMO Case records, associations, direct labels, pending-delete
  marking, and human-only atomic deletion.
  """

  alias RintoPMO.Cases.{Reads, Writes}
  alias RintoPMO.Knowledge.Labels

  defdelegate list(params \\ %{}, opts \\ []), to: Reads
  defdelegate search(params, opts \\ []), to: Reads
  defdelegate show(id), to: Reads
  defdelegate list_edits(id, params \\ %{}, opts \\ []), to: Reads
  defdelegate list_for_knowledge(type, knowledge_id, params \\ %{}, opts \\ []), to: Reads
  defdelegate list_links(id, target_kind, params \\ %{}, opts \\ []), to: Reads
  defdelegate deletion_impact(id, opts \\ []), to: Reads
  defdelegate deletion_impact_page(id, params, opts \\ []), to: Reads

  defdelegate register(attrs, audit), to: Writes
  defdelegate update(id, attrs, audit), to: Writes
  defdelegate void(id, audit), to: Writes
  defdelegate unvoid(id, expected_seq, audit), to: Writes
  defdelegate link_knowledge(case_id, type, target_id, audit), to: Writes
  defdelegate unlink_knowledge(case_id, type, target_id, audit), to: Writes
  defdelegate link_case(from_id, to_id, kind, audit), to: Writes
  defdelegate unlink_case(from_id, to_id, kind, audit), to: Writes
  defdelegate delete_permanently(id, expected_seq, audit, opts \\ []), to: Writes

  @spec list_labels(String.t()) :: {:ok, [Labels.label()]} | {:error, :not_found}
  def list_labels(id), do: Labels.list_for(:case, id)

  @spec bind_label(String.t(), String.t(), map() | nil) ::
          {:ok, Labels.label()} | {:error, term()}
  def bind_label(id, label_id, audit \\ nil), do: Labels.bind(:case, id, {:id, label_id}, audit)

  @spec bind_label_with_status(String.t(), String.t(), map() | nil) ::
          {:ok, %{label: Labels.label(), bound: boolean()}} | {:error, term()}
  def bind_label_with_status(id, label_id, audit \\ nil),
    do: Labels.bind_with_status(:case, id, {:id, label_id}, audit)

  @spec unbind_label(String.t(), String.t(), map() | nil) ::
          {:ok, %{unbound: boolean()}} | {:error, term()}
  def unbind_label(id, label_id, audit \\ nil), do: Labels.unbind(:case, id, label_id, audit)
end
