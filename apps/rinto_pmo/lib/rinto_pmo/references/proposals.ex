defmodule RintoPMO.References.Proposals do
  @moduledoc "Pins cited proposal diffs before committing or forwarding prose."

  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.References
  alias RintoPMO.References.{Guard, Reference}
  alias RintoPMO.Repo

  @doc "Bind in the caller's write transaction."
  def bind(repo, texts) do
    ids = texts |> Enum.flat_map(&proposal_ids/1) |> Enum.uniq()
    owners = WorkingCopies.snapshots(ids)

    # A caller can already hold a document write lock. Sort normal pins by
    # parent, but don't wait on a competing writer if we've arrived out of order.
    ids
    |> Enum.sort_by(&{owner_id(owners[&1]), &1})
    |> Enum.reduce_while(:ok, fn id, :ok ->
      case WorkingCopies.pin_reference(repo, id) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp owner_id(nil), do: nil
  defp owner_id(snapshot), do: snapshot.document_id

  @doc "Commit proposal snapshots before sending their links outside PMO."
  def before_forward(text) do
    if String.contains?(text, "rinto://proposal/"), do: bind_before_forward(text), else: :ok
  end

  defp bind_before_forward(text) do
    Repo.transact(fn repo ->
      with :ok <- bind(repo, [text]), do: {:ok, :bound}
    end)
    |> Guard.unwrap_error()
    |> case do
      {:ok, :bound} -> :ok
      error -> error
    end
  end

  defp proposal_ids(text) when is_binary(text) do
    with true <- String.contains?(text, "rinto://proposal/"),
         {:ok, refs} <- References.extract(text) do
      for %{reference: %Reference{type: "proposal", key: id}} <- refs, do: id
    else
      _ -> []
    end
  end

  defp proposal_ids(_text), do: []
end
