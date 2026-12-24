defmodule RintoPMO.Requirements.History do
  @moduledoc false

  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Body, Requirement}
  alias RintoPMO.Reviews.Authority

  @catalog "tool:requirement-list_revisions"

  def directory(caller, id) do
    read(caller, @catalog, id, fn req ->
      with {:ok, rows} <- Body.directory(Repo, req), do: {:ok, directory_view(caller, rows)}
    end)
  end

  def exact(caller, id, rid) do
    read(caller, Body.history_grant(), id, fn req ->
      with {:ok, revision} <- Body.resolve(Repo, req, {:revision, rid}) do
        {:ok, Body.public(revision, with_parent: web?(caller), include_content_ref: web?(caller))}
      end
    end)
  end

  # REST has installation-owner full read access to each exact version of the
  # same requirement. Body.directory/2 and resolve/3 scope through its binding.
  # The MCP directory-only capability never receives the parent relation or
  # physical document identifiers.
  defp directory_view({:web, _, _}, rows), do: rows

  defp directory_view(_, rows),
    do:
      Enum.map(
        rows,
        &Map.drop(&1, [:parent_body_revision_id, :content_document_id, :document_revision_id])
      )

  defp web?({:web, _, _}), do: true
  defp web?(_), do: false

  defp read(caller, key, id, read) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, key) do
      result =
        case Repo.get(Requirement, id) do
          nil -> {:error, :not_found}
          req -> read.(req)
        end

      with {:ok, auth} <- Authority.read(caller), :ok <- Authority.need(auth, key), do: result
    end
  end
end
