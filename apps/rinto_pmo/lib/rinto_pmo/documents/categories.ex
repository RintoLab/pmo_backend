defmodule RintoPMO.Documents.Categories do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Documents.{Category, Document, Scope}
  alias RintoPMO.References.Guard
  alias RintoPMO.Repo

  def list, do: Repo.all(from c in Category, order_by: [c.position, c.id])

  def view(category), do: Map.take(category, [:id, :name, :position])

  def create(attrs),
    do: %Category{} |> Category.changeset(attrs) |> Repo.insert() |> handle_name()

  def update(id, attrs) do
    Repo.get!(Category, id) |> Category.changeset(attrs) |> Repo.update() |> handle_name()
  end

  def delete(id) do
    Category
    |> Repo.get!(id)
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.no_assoc_constraint(:documents, name: :documents_category_id_fkey)
    |> Repo.delete()
    |> case do
      {:error, %Ecto.Changeset{errors: [documents: _]}} ->
        {:error, :document_category_in_use, %{category_id: id}}

      result ->
        result
    end
  end

  # Action authorization (owner or the explicit category-bind grant) is done
  # by the caller. Category changes cannot implicitly transfer ownership.
  def assign(id, %{"category_id" => category_id} = attrs) do
    Repo.transact(fn repo ->
      with {:ok, document, head} <- Scope.locked_head(repo, id, :write),
           :ok <- Scope.verify_binding(document, attrs),
           :ok <- independent(document),
           {:ok, updated} <- assign_locked(repo, document, category_id) do
        {:ok, %{updated | latest_revision: head}}
      end
    end)
    |> Guard.unwrap_error()
  end

  def assign(_id, _attrs),
    do:
      {:error, :validation_error, %{category_id: ["must be explicit, null clears the category"]}}

  defp assign_locked(repo, document, value) do
    document
    |> Ecto.Changeset.cast(%{"category_id" => value}, [:category_id])
    |> Ecto.Changeset.foreign_key_constraint(:category_id)
    |> repo.update()
  end

  defp independent(%Document{content_format: :blocks_v2, requirement_id: nil, archived_at: nil}),
    do: :ok

  defp independent(_), do: {:error, {:document_read_only, %{}}}

  defp handle_name({:error, %Ecto.Changeset{} = changeset} = error) do
    case Keyword.get(changeset.errors, :name) do
      {_message, opts} ->
        if opts[:constraint] == :unique,
          do: {:error, :duplicate_document_category, %{}},
          else: error

      _ ->
        error
    end
  end

  defp handle_name(result), do: result
end
