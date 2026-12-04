defmodule RintoPMO.WorksetPrototypes do
  @moduledoc """
  Static prototypes owned by worksets. File paths are database keys, not paths
  on the server. A committed batch appends files without replacing earlier ones.
  """
  use RintoPMO, :context

  alias Ecto.Changeset
  alias RintoPMO.Reviews.Review
  alias RintoPMO.WorksetPrototypes.Asset
  alias RintoPMO.WorksetPrototypes.Bundle
  alias RintoPMO.WorksetPrototypes.Prototype

  @max_prototypes 100

  def list(workset_id) do
    Repo.get!(Review, workset_id)

    Repo.all(
      from p in Prototype,
        where: p.workset_id == ^workset_id,
        order_by: [asc: p.inserted_at, asc: p.id]
    )
  end

  def get!(workset_id, prototype_id),
    do: Repo.get_by!(Prototype, workset_id: workset_id, id: prototype_id)

  def create(workset_id, attrs) do
    with {:ok, bundle} <- Bundle.decode(attrs["files"]) do
      Repo.transact(fn ->
        workset_id |> lock_editable!() |> create_prototype(attrs, bundle)
      end)
    end
  end

  def append(workset_id, prototype_id, files) do
    with {:ok, bundle} <- Bundle.decode(files) do
      Repo.transact(fn ->
        # Serializes appends, creations and archive/restore on this workset.
        workset = lock_editable!(workset_id)
        save_batch(workset, get!(workset.id, prototype_id), bundle)
      end)
    end
  end

  @doc "Looks up an asset only within a prototype already authorized by the caller."
  def fetch_asset(prototype_id, path) do
    if Bundle.valid_path?(path) do
      case Repo.get_by(Asset, prototype_id: prototype_id, path: path) do
        %Asset{bytes: bytes} -> {:ok, bytes}
        nil -> {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  defp create_prototype(workset, attrs, bundle) do
    changeset = Prototype.changeset(%Prototype{workset_id: workset.id}, attrs)

    with :ok <- check_workset_limit(workset.id),
         {:ok, prototype} <- Repo.insert(changeset) do
      save_batch(workset, prototype, bundle)
    end
  end

  defp lock_editable!(id) do
    workset = Repo.one!(from w in Review, where: w.id == ^id, lock: "FOR UPDATE")
    if workset.archived_at, do: Repo.rollback(:review_archived)
    workset
  end

  defp check_workset_limit(id) do
    count = Repo.aggregate(from(p in Prototype, where: p.workset_id == ^id), :count)
    if count < @max_prototypes, do: :ok, else: {:error, :prototype_too_large}
  end

  defp save_batch(workset, prototype, bundle) do
    count = prototype.file_count + bundle.count
    bytes = prototype.byte_size + bundle.byte_size

    with :ok <- check_batch(prototype, bundle, count, bytes) do
      Repo.insert_all(Asset, Enum.map(bundle.assets, &Map.put(&1, :prototype_id, prototype.id)))
      workset |> Changeset.change(updated_at: DateTime.utc_now()) |> Repo.update!()

      prototype
      |> Changeset.change(
        file_count: count,
        byte_size: bytes,
        ready: prototype.ready or Enum.any?(bundle.assets, &(&1.path == prototype.entry_path))
      )
      |> Repo.update()
    end
  end

  defp check_batch(prototype, bundle, count, bytes) do
    paths = Enum.map(bundle.assets, & &1.path)
    existing = Repo.all(from a in Asset, where: a.prototype_id == ^prototype.id, select: a.path)
    all = existing ++ paths
    reserved = if prototype.entry_path in all, do: all, else: [prototype.entry_path | all]

    cond do
      not Bundle.within_limits?(count, bytes) -> {:error, :prototype_too_large}
      path_conflict?(reserved) -> {:error, :prototype_path_conflict}
      true -> :ok
    end
  end

  defp path_conflict?(paths) do
    # A directory prefix cannot itself be an asset. Test all ancestors, rather
    # than only adjacent strings: names with other punctuation can sort between them.
    set = MapSet.new(paths)
    MapSet.size(set) != length(paths) or Enum.any?(paths, &file_ancestor?(&1, set))
  end

  defp file_ancestor?(path, paths) do
    case :binary.matches(path, "/") do
      [] ->
        false

      offsets ->
        Enum.any?(offsets, fn {offset, _} ->
          MapSet.member?(paths, binary_part(path, 0, offset))
        end)
    end
  end
end
