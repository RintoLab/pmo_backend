defmodule RintoPMO.Knowledge.Cases do
  @moduledoc "One directly recorded decision, with immutable, independently readable corrections."
  use RintoPMO, :context

  alias RintoPMO.Knowledge.Cases.{Classification, Input, Reads, Record, Revision, Snapshot}
  alias RintoPMO.Knowledge.Request

  @private [log: false, telemetry_event: nil]

  def call(op, params, ctx) do
    with {:ok, p} <- Input.parse(op, params) do
      execute(op, p, ctx)
    end
  end

  defp execute(op, p, ctx) when op in [:register, :revise] do
    Repo.transact(fn -> write(op, p, ctx) end)
  end

  defp execute(op, p, ctx), do: Reads.fetch(op, p, ctx)

  defp write(op, p, ctx) do
    with {:ok, record, base, old} <- target(op, p),
         :ok <- Snapshot.authorize(p["snapshot"], old, ctx) do
      scope = ctx.actor_id <> "/" <> Map.get(p, "case_id", "library")

      Request.run("case_#{op}", scope, p["request_id"], Map.delete(p, "request_id"), fn ->
        submit(record, base, old, p, ctx)
      end)
    end
  end

  defp target(:register, _), do: {:ok, nil, nil, %{}}

  defp target(:revise, %{"case_id" => id, "expected_revision_id" => rid}) do
    with %Record{} = record <-
           Repo.one(from(c in Record, where: c.id == ^id, lock: "FOR UPDATE"), @private),
         %Revision{} = base <- Repo.get_by(Revision, [id: rid, case_id: id], @private) do
      {:ok, record, base, Map.put(base.snapshot, "labels", Snapshot.labels(rid))}
    else
      nil -> {:error, :not_found}
    end
  end

  defp submit(%{current_revision_id: current}, %{id: base}, _, _, _) when current != base,
    do: {:error, {:case_revision_conflict, %{current_revision_id: current}}}

  defp submit(record, base, old, p, ctx) do
    with {:ok, actor, snapshot} <- Snapshot.build(p["snapshot"], old, ctx) do
      if old == snapshot do
        receipt(base, "unchanged")
      else
        append(record, base, snapshot, p["change_note"], actor, ctx)
      end
    end
  end

  defp append(record, base, snapshot, note, actor, ctx) do
    now = DateTime.utc_now()
    rid = UUIDv7.generate()

    root =
      record ||
        %Record{
          id: UUIDv7.generate(),
          registered_at: now,
          registered_by_id: actor["id"],
          registered_by: actor,
          registered_via: ctx.channel
        }

    next = %{root | current_revision_id: rid, updated_at: now}
    {labels, data} = Map.pop!(snapshot, "labels")

    revision = %Revision{
      id: rid,
      case_id: root.id,
      snapshot: data,
      change_note: note,
      authored_by_id: actor["id"],
      authored_by: actor,
      authored_at: now,
      authored_via: ctx.channel,
      previous_revision_id: base && base.id,
      version: if(base, do: base.version + 1, else: 1)
    }

    if ctx.fits_version?.(
         Reads.detail(next, revision, labels),
         Reads.history_item(revision),
         Reads.list_item(next, revision)
       ) do
      if is_nil(record), do: Repo.insert!(next, @private)
      Repo.insert!(revision, @private)
      Repo.insert_all(Classification, Enum.map(labels, &binding_row(&1, rid)), @private)

      if record do
        record
        |> Ecto.Changeset.change(current_revision_id: rid, updated_at: now)
        |> Repo.update!(@private)
      end

      receipt(revision, if(base, do: "revised", else: "created"))
    else
      Input.invalid("snapshot", "too_large")
    end
  end

  defp binding_row(l, rid),
    do: %{
      revision_id: rid,
      label_id: l["id"],
      property_id: l["property_id"],
      name: l["name"],
      value: l["value"]
    }

  defp receipt(rev, status),
    do:
      {:ok,
       %{
         "case_id" => rev.case_id,
         "revision_id" => rev.id,
         "version" => rev.version,
         "status" => status
       }}
end
