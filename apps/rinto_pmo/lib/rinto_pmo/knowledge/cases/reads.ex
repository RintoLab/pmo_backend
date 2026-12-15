defmodule RintoPMO.Knowledge.Cases.Reads do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Knowledge.Cases.{Citation, Classification, Input, Record, Revision, Snapshot}
  alias RintoPMO.Knowledge.{Fact, FactReads, FactRevision, Label}

  @private [log: false, telemetry_event: nil]

  def fetch(:show, p, _ctx) do
    q =
      from c in Record,
        join: r in Revision,
        on: c.id == r.case_id,
        where: c.id == ^p["case_id"],
        select: {c, r}

    q =
      if rid = p["revision_id"],
        do: where(q, [_, r], r.id == ^rid),
        else: where(q, [c, r], r.id == c.current_revision_id)

    case Repo.one(q, @private) do
      nil -> {:error, :not_found}
      {c, r} -> {:ok, detail(c, r, Snapshot.labels(r.id))}
    end
  end

  def fetch(op, p, ctx) do
    scope = {ctx.actor_id, op, Map.drop(p, ~w(limit cursor))}
    limit = Map.get(p, "limit", 20)

    with {:ok, key} <- ctx.verify.(scope, p["cursor"]),
         {:ok, header, query} <- query(op, p, key) do
      items = query |> limit(^(limit + 1)) |> Repo.all(@private) |> Enum.map(&row(op, &1))
      ctx.page.(scope, header, items, limit)
    end
  end

  def detail(c, r, labels) do
    history_item(r)
    |> Map.merge(
      Map.take(c, [:current_revision_id, :registered_by, :registered_at, :registered_via])
    )
    |> Map.merge(%{
      previous_revision_id: r.previous_revision_id,
      snapshot: Map.put(r.snapshot, "labels", labels)
    })
  end

  def history_item(r) do
    r
    |> Map.take([:case_id, :version, :authored_at, :authored_by, :authored_via, :change_note])
    |> Map.put(:revision_id, r.id)
  end

  def list_item(c, r) do
    s = r.snapshot

    %{
      case_id: c.id,
      revision_id: r.id,
      version: r.version,
      updated_at: c.updated_at,
      subject: s["subject"],
      decision: s["decision"],
      decision_kind: s["decision_kind"],
      decided_at: s["decided_at"],
      selected_key: s["selected_key"],
      selected_summary: choice(s)
    }
  end

  defp choice(s), do: Enum.find(s["options"], &(&1["key"] == s["selected_key"]))["summary"]

  defp query(:list, %{"label_ids" => ids} = p, key) do
    if Repo.aggregate(where(Label, [l], l.id in ^ids), :count, @private) == length(ids) do
      matches = from l in Classification, where: l.label_id in ^ids, select: l.revision_id

      matches =
        if p["label_match"] == "all",
          do: from(l in matches, group_by: l.revision_id, having: count() == ^length(ids)),
          else: matches

      q =
        from c in Record,
          join: r in Revision,
          on: r.id == c.current_revision_id,
          where: r.id in subquery(matches),
          order_by: [desc: c.updated_at, desc: c.id],
          select: {c, r}

      {:ok, %{}, q |> keyword(p["q"]) |> issue(p) |> after_item(:list, key)}
    else
      Input.invalid("label_ids", "unavailable")
    end
  end

  defp query(:history, %{"case_id" => id}, key) do
    with {:ok, c} <- root(id) do
      q =
        from r in Revision,
          join: tip in Revision,
          on: tip.id == ^c.current_revision_id,
          where: r.case_id == ^id and r.version <= tip.version,
          order_by: [desc: r.version],
          select:
            struct(r, [
              :id,
              :case_id,
              :version,
              :authored_at,
              :authored_by,
              :authored_via,
              :change_note
            ])

      {:ok, %{case_id: id, current_revision_id: c.current_revision_id},
       after_item(q, :history, key)}
    end
  end

  defp query(:forward, %{"habit_id" => id, "habit_revision_id" => rid}, key) do
    target =
      from f in Fact.of_type(:habit),
        join: r in FactRevision,
        on: r.fact_id == f.id,
        where: f.id == ^id and r.id == ^rid,
        select: %{habit_id: f.id, habit_revision_id: r.id, base_revision_id: r.base_revision_id}

    case Repo.one(target, @private) do
      nil ->
        {:error, :not_found}

      header ->
        q = from x in relations(), where: x.habit_revision_id == ^rid, order_by: x.case_id
        {:ok, header, after_item(q, :forward, key)}
    end
  end

  defp query(:reverse, %{"case_id" => id, "all_versions" => all} = p, key) do
    rid = p["case_revision_id"]

    with {:ok, _} <- root(id),
         true <-
           all or
             Repo.exists?(from(r in Revision, where: r.case_id == ^id and r.id == ^rid), @private) do
      q = from x in relations(), where: x.case_id == ^id, order_by: [desc: x.habit_revision_id]
      q = if all, do: q, else: where(q, [x], x.case_revision_id == ^rid)

      {:ok, %{case_id: id, case_revision_id: rid, all_versions: all},
       after_item(q, :reverse, key)}
    else
      _ -> {:error, :not_found}
    end
  end

  defp root(id) do
    case Repo.get(Record, id, @private) do
      nil -> {:error, :not_found}
      c -> {:ok, c}
    end
  end

  defp keyword(q, nil), do: q

  defp keyword(q, value) do
    where(
      q,
      [_, r],
      fragment("strpos(lower(?->>'subject'),lower(?)) > 0", r.snapshot, ^value) or
        fragment("strpos(lower(?->>'conditions'),lower(?)) > 0", r.snapshot, ^value) or
        fragment("strpos(lower(?->>'decision'),lower(?)) > 0", r.snapshot, ^value)
    )
  end

  defp issue(q, %{"issue_id" => i, "workspace_id" => w}) do
    pin = %{"sources" => [%{"kind" => "issue", "issue_id" => i, "workspace_id" => w}]}
    where(q, [_, r], fragment("? @> ?", r.snapshot, type(^pin, :map)))
  end

  defp issue(q, _), do: q

  defp after_item(q, _, nil), do: q

  defp after_item(q, :list, {us, id}) do
    at = DateTime.from_unix!(us, :microsecond)
    where(q, [c], c.updated_at < ^at or (c.updated_at == ^at and c.id < ^id))
  end

  defp after_item(q, :history, v), do: where(q, [r], r.version < ^v)
  defp after_item(q, :forward, id), do: where(q, [x], x.case_id > ^id)
  defp after_item(q, :reverse, id), do: where(q, [x], x.habit_revision_id < ^id)

  defp relations do
    from x in Citation,
      join: c in Record,
      on: c.id == x.case_id,
      join: r in Revision,
      on: r.id == x.case_revision_id,
      join: h in Fact,
      on: h.id == x.habit_id and h.type == :habit,
      join: v in FactRevision,
      on: v.id == x.habit_revision_id,
      select:
        {x, c.current_revision_id, r,
         struct(h, [:current_revision_id, :pending_revision_id, :archived_at]),
         struct(v, [:id, :status, :subject, :habit_content_seq, :base_revision_id])}
  end

  defp row(:list, {c, r}),
    do: {{DateTime.to_unix(c.updated_at, :microsecond), c.id}, list_item(c, r)}

  defp row(:history, r), do: {r.version, history_item(r)}

  defp row(op, {x, current, r, h, v}) do
    id = if op == :forward, do: x.case_id, else: x.habit_revision_id

    metadata = %{
      case_current_revision_id: current,
      habit_id: x.habit_id,
      habit_revision_id: v.id,
      base_revision_id: v.base_revision_id,
      content_seq: v.habit_content_seq,
      habit_subject: inline_subject(v.subject),
      classification: FactReads.classify(h, v),
      archived_at: h.archived_at
    }

    data = Map.take(x, [:case_id, :case_revision_id, :impact_note, :change_kind, :effect])
    {id, Map.merge(cited_case(data, r), metadata)}
  end

  def cited_case(data, r) do
    s = r.snapshot

    Map.merge(data, %{
      case_version: r.version,
      case_subject: s["subject"],
      conditions: s["conditions"],
      selected_key: s["selected_key"],
      selected_summary: choice(s),
      decision: s["decision"]
    })
  end

  defp inline_subject(s) when byte_size(s) in 1..512, do: s
  defp inline_subject(_), do: nil
end
