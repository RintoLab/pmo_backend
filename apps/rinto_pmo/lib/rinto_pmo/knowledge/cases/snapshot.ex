defmodule RintoPMO.Knowledge.Cases.Snapshot do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMO.Knowledge.Cases.{Classification, Input}
  alias RintoPMO.Knowledge.Label
  alias RintoPMO.Reviews

  @private [log: false, telemetry_event: nil]
  @pins ~w(key kind anchor document_id draft_book_id version revision_id)

  # Check the submitted base, never the newest document or Case. This must run
  # on replay as well, but does not consult a source for an unchanged pin.
  def authorize(s, old, ctx) do
    cond do
      not Enum.all?(s["sources"], &allowed?(&1, old, ctx)) -> {:error, :case_forbidden}
      ctx.channel == "http_api" -> reject_selectors(s)
      true -> :ok
    end
  end

  # This is a channel restriction, so it must apply before cross-channel replay.
  defp reject_selectors(s) do
    cond do
      "human" in s["decider_ids"] ->
        Input.invalid("snapshot.decider_ids")

      index = Enum.find_index(s["reasons"], &(&1["actor_id"] == "human")) ->
        Input.invalid("snapshot.reasons.#{index}.actor_id")

      true ->
        :ok
    end
  end

  defp allowed?(%{"kind" => kind} = source, old, ctx) when kind in ["draft_book", "document"],
    do: kind in ctx.sources or not is_nil(previous_pin(source, old))

  defp allowed?(_, _, _), do: true

  defp previous_pin(s, old) do
    keys = if s["kind"] == "draft_book", do: @pins -- ["revision_id"], else: @pins
    Enum.find(Map.get(old, "sources", []), &(Map.take(&1, keys) == Map.take(s, keys)))
  end

  def build(s, old, ctx) do
    with {:ok, actor, deciders, human} <- identify(s, old, ctx),
         {:ok, labels} <- classify(s["label_ids"], old),
         {:ok, reasons} <-
           map_rows(s["reasons"], "reasons", &reason(&1, old, actor, deciders, human, s)),
         {:ok, sources} <- map_rows(s["sources"], "sources", &source(&1, old)) do
      snapshot =
        s
        |> Map.drop(~w(decider_ids label_ids))
        |> Map.merge(%{
          "reasons" => reasons,
          "sources" => sources,
          "deciders" => deciders,
          "labels" => labels
        })

      {:ok, actor, snapshot}
    end
  end

  def labels(rid) do
    from(l in Classification,
      where: l.revision_id == ^rid,
      order_by: l.label_id,
      select: %{
        "id" => l.label_id,
        "property_id" => l.property_id,
        "name" => l.name,
        "value" => l.value
      }
    )
    |> Repo.all(@private)
  end

  defp classify(ids, old) do
    labels = Map.get(old, "labels", [])

    if ids == Enum.map(labels, & &1["id"]) do
      {:ok, labels}
    else
      rows =
        from(l in Label,
          where: l.id in ^ids,
          order_by: l.id,
          select: %{
            "id" => l.id,
            "property_id" => l.property_id,
            "name" => l.name,
            "value" => l.value
          }
        )
        |> Repo.all(@private)

      if length(rows) == length(ids),
        do: {:ok, rows},
        else: Input.invalid("snapshot.label_ids", "unavailable")
    end
  end

  defp identify(s, old, ctx) do
    ids = [ctx.actor_id | s["decider_ids"]] -- ["human"]

    actors =
      from(a in Actor,
        where:
          (a.kind == :human and a.source == :human) or
            (a.kind == :agent and a.source == :multica and a.id in ^ids),
        select: %{id: a.id, name: a.name, kind: a.kind}
      )
      |> Repo.all(@private)
      |> Map.new(fn a ->
        {a.id, %{"id" => a.id, "name" => a.name, "kind" => to_string(a.kind)}}
      end)

    human =
      if ctx.channel == "mcp",
        do: Enum.find_value(actors, &human_id/1)

    deciders = s["decider_ids"] |> Enum.map(&resolve(&1, human)) |> Enum.uniq() |> Enum.sort()
    kinds = Enum.map(deciders, &get_in(actors, [&1, "kind"])) |> Enum.uniq() |> Enum.sort()

    if kinds == expected(s["decision_kind"]) and Map.has_key?(actors, ctx.actor_id) do
      previous = Map.new(Map.get(old, "deciders", []), &{&1["id"], &1})
      {:ok, actors[ctx.actor_id], Enum.map(deciders, &Map.get(previous, &1, actors[&1])), human}
    else
      Input.invalid("snapshot.decider_ids")
    end
  end

  defp human_id({id, %{"kind" => "human"}}), do: id
  defp human_id(_), do: nil

  defp expected("human"), do: ["human"]
  defp expected("agent"), do: ["agent"]
  defp expected("joint"), do: ["agent", "human"]
  defp resolve("human", human), do: human
  defp resolve(id, _), do: id

  defp map_rows(rows, name, fun) do
    rows
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {row, i}, {:ok, acc} ->
      case fun.(row) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        {:error, key} -> {:halt, Input.invalid("snapshot.#{name}.#{i}" <> key, "unavailable")}
      end
    end)
    |> then(fn
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end)
  end

  defp reason(%{"kind" => "unknown"} = r, _, _, _, _, _), do: {:ok, r}

  defp reason(%{"kind" => "inferred"} = r, old, actor, _, _, _) do
    previous = Enum.find(Map.get(old, "reasons", []), &(Map.delete(&1, "inferred_by") == r))
    {:ok, previous || Map.put(r, "inferred_by", actor)}
  end

  defp reason(r, _, _, deciders, human, s) do
    who = Enum.find(deciders, &(&1["id"] == resolve(r["actor_id"], human)))

    cond do
      is_nil(who) -> {:error, ".actor_id"}
      not Enum.any?(s["sources"], &(&1["key"] == r["source_key"])) -> {:error, ".source_key"}
      true -> {:ok, r |> Map.delete("actor_id") |> Map.put("actor", who)}
    end
  end

  defp source(%{"kind" => kind} = s, old) when kind in ["document", "draft_book"] do
    case previous_pin(s, old) do
      nil -> pin(s)
      prior -> {:ok, Map.put(s, "revision_id", prior["revision_id"])}
    end
  end

  defp source(s, _), do: {:ok, s}

  defp pin(%{"kind" => "draft_book"} = s) do
    id =
      from(r in Reviews.DocumentRevision,
        join: d in Reviews.ReviewDocument,
        on: d.id == r.document_id,
        where:
          d.review_id == ^s["draft_book_id"] and d.id == ^s["document_id"] and
            r.version == ^s["version"],
        select: r.id
      )
      |> Repo.one(@private)

    if id, do: {:ok, Map.put(s, "revision_id", id)}, else: {:error, ".version"}
  end

  defp pin(s) do
    q =
      from r in DocumentRevision,
        where: r.id == ^s["revision_id"] and r.document_id == ^s["document_id"]

    if Repo.exists?(q, @private), do: {:ok, s}, else: {:error, ".revision_id"}
  end
end
