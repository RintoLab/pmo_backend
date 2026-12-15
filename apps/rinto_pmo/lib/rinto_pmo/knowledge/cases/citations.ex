defmodule RintoPMO.Knowledge.Cases.Citations do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Knowledge.Cases.{Citation, Input, Reads, Revision}

  @private [log: false, telemetry_event: nil]
  @fields [:case_id, :case_revision_id, :impact_note, :change_kind, :effect]

  # A trusted adapter supplies the admission check only after authorizing the
  # whole operation. Absence must not add even an empty key to old fingerprints.
  def extract(:habit, %{case_refs: rows} = p, admit) when is_function(admit, 1) do
    with {:ok, refs} <- Input.citations(rows) do
      {:ok, Map.delete(p, :case_refs), Enum.map(refs, &pick/1)}
    else
      {:error, {code, details}} -> {:error, code, details}
    end
  end

  def extract(:habit, %{case_refs: _}, _), do: {:error, :case_forbidden}
  def extract(_, p, _), do: {:ok, p, :omitted}

  defp pick(row), do: Map.new(@fields, &{&1, Map.fetch!(row, Atom.to_string(&1))})

  def attach(input, :omitted), do: input
  def attach(input, refs), do: Map.put(input, :case_refs, refs)

  def canonical(%{case_refs: refs} = input),
    do: %{input | case_refs: Enum.sort_by(refs, & &1.case_id)}

  def canonical(input), do: input

  def validate(%{case_refs: [_ | _] = refs}, admit) do
    ids = Enum.map(refs, & &1.case_revision_id)

    revisions =
      Repo.all(from(r in Revision, where: r.id in ^ids), @private) |> Map.new(&{&1.id, &1})

    refs
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {ref, index}, _ ->
      check(ref, revisions[ref.case_revision_id], admit, "case_refs.#{index}")
    end)
  end

  def validate(_, _), do: :ok

  defp check(%{case_id: id} = ref, %Revision{case_id: id} = rev, admit, path) do
    if admit.(Reads.cited_case(ref, rev)),
      do: {:cont, :ok},
      else: {:halt, Input.invalid(path, "too_large")}
  end

  defp check(_, _, _, path),
    do: {:halt, Input.invalid(path <> ".case_revision_id", "unavailable")}

  def same?(%{case_refs: refs}, revision), do: refs == for_revision(revision.id)
  def same?(_, _), do: true

  def persist(%{type: :fact}, _, _), do: :ok

  def persist(habit, revision, selection) do
    refs =
      case selection do
        :omitted -> for_revision(habit.current_revision_id)
        explicit -> explicit
      end

    rows = Enum.map(refs, &Map.merge(&1, %{habit_id: habit.id, habit_revision_id: revision.id}))
    Repo.insert_all(Citation, rows, @private)
    :ok
  end

  defp for_revision(nil), do: []

  defp for_revision(id) do
    from(x in Citation,
      where: x.habit_revision_id == ^id,
      order_by: x.case_id,
      select: map(x, ^@fields)
    )
    |> Repo.all(@private)
  end
end
