defmodule RintoPMO.Requirements.Tree do
  @moduledoc false
  import Ecto.Query
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.Requirement

  def load(project_ids) do
    Repo.all(from requirement in Requirement, where: requirement.project_id in ^project_ids)
  end

  def descendants(requirements, ids, open_only? \\ false) do
    by_id = Map.new(requirements, &{&1.id, &1})
    children = Enum.group_by(requirements, & &1.parent_id, & &1.id)
    walk(ids, by_id, children, %{}, open_only?) |> Map.keys() |> Enum.sort()
  end

  def open?(requirement),
    do: is_nil(requirement.archived_at) and requirement.status in Requirement.open_statuses()

  def leaf?(requirement_id) do
    not Repo.exists?(
      from r in Requirement, where: r.parent_id == ^requirement_id and is_nil(r.archived_at)
    )
  end

  def active_descendants(requirements, id) do
    children = requirements |> Enum.reject(& &1.archived_at) |> Enum.group_by(& &1.parent_id)
    active_descendants(children, Map.get(children, id, []), [])
  end

  defp active_descendants(_children, [], acc), do: acc

  defp active_descendants(children, [node | rest], acc) do
    acc = active_descendants(children, Map.get(children, node.id, []), [node | acc])
    active_descendants(children, rest, acc)
  end

  # Scheduling never treats a parent as a leaf merely because none of its
  # children can enter the open plan.
  def open_structural_leaves(requirements, roots) do
    by_id = Map.new(requirements, &{&1.id, &1})
    children = requirements |> Enum.sort_by(& &1.id) |> Enum.group_by(& &1.parent_id)

    roots
    |> Enum.sort()
    |> Enum.map(&Map.fetch!(by_id, &1))
    |> open_leaves(children, [])
    |> Enum.reverse()
  end

  defp open_leaves([], _children, acc), do: acc

  defp open_leaves([node | rest], children, acc) do
    acc =
      if open?(node) do
        case Map.get(children, node.id, []) do
          [] -> [node | acc]
          nested -> open_leaves(nested, children, acc)
        end
      else
        acc
      end

    open_leaves(rest, children, acc)
  end

  def leaf_ids(requirements) do
    parents = requirements |> Enum.filter(&is_nil(&1.archived_at)) |> MapSet.new(& &1.parent_id)
    requirements |> Enum.reject(&MapSet.member?(parents, &1.id)) |> MapSet.new(& &1.id)
  end

  def ancestry(requirements, id), do: ancestors(Map.new(requirements, &{&1.id, &1}), id, [])

  defp ancestors(_by_id, nil, acc), do: acc

  defp ancestors(by_id, id, acc) do
    requirement = Map.fetch!(by_id, id)
    ancestors(by_id, requirement.parent_id, [requirement | acc])
  end

  defp walk([], _by_id, _children, visited, _open_only?), do: visited

  defp walk([id | rest], by_id, children, visited, open_only?) do
    if Map.has_key?(visited, id) or (open_only? and not open?(Map.fetch!(by_id, id))) do
      walk(rest, by_id, children, visited, open_only?)
    else
      walk(
        Map.get(children, id, []) ++ rest,
        by_id,
        children,
        Map.put(visited, id, true),
        open_only?
      )
    end
  end
end
