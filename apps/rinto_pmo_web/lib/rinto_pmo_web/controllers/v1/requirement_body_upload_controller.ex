defmodule RintoPMOWeb.V1.RequirementBodyUploadController do
  use RintoPMOWeb, :controller
  import Ecto.Query

  alias RintoPMO.{Attachments, Repo}
  alias RintoPMO.Requirements.{Body, Discussion, Lifecycle, Requirement}
  alias RintoPMO.Reviews.Authority
  alias RintoPMOWeb.Plugs.ActorToken

  def create(conn, _) do
    caller = ActorToken.draft_book_caller(conn)

    with {:ok, id} <- cast(conn.path_params["id"]),
         {:ok, target, attrs} <- input(conn.body_params),
         {:ok, grant} <- prepare(caller, id, target, attrs),
         {:ok, _} <- Authority.read(caller),
         do: conn |> put_status(:created) |> json(%{data: grant})
  end

  defp prepare(caller, id, target, attrs) do
    Repo.transact(fn repo ->
      with {:ok, auth} <- Authority.lock_caller(repo, caller),
           :ok <- Lifecycle.lock_tree(),
           %Requirement{} = req <-
             repo.one(from(r in Requirement, where: r.id == ^id, lock: "FOR UPDATE")),
           :ok <- Lifecycle.writable(req),
           :ok <- writable_target(repo, auth, req, target) do
        issue_grant(attrs, auth.actor_id)
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  defp issue_grant(attrs, actor_id) do
    case Attachments.prepare_upload(Map.put(attrs, :actor_id, actor_id)) do
      {:ok, grant} -> {:ok, grant}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp writable_target(_repo, _auth, %{content_source: :legacy}, _),
    do: {:error, :legacy_content_not_connected}

  defp writable_target(repo, _auth, req, {:edit, base}) do
    with {:ok, current} <- Body.resolve(repo, req, :current) do
      if current.body_revision_id == base, do: :ok, else: {:error, :stale_requirement_body}
    end
  end

  defp writable_target(repo, auth, req, {:discussion, rid, root}),
    do: Discussion.check_attachment_upload(repo, auth, req, rid, root)

  defp input(%{"content_type" => type, "target" => raw} = params) when is_binary(type) do
    filename = Map.get(params, "filename", "")

    with true <-
           is_binary(filename) and Map.keys(params) -- ~w(content_type filename target) == [],
         {:ok, target} <- target(raw) do
      {:ok, target, %{content_type: type, filename: filename}}
    else
      _ -> invalid()
    end
  end

  defp input(_), do: invalid()

  defp target(%{"base_body_revision_id" => id} = map) when map_size(map) == 1 do
    with {:ok, base} <- cast(id), do: {:ok, {:edit, base}}
  end

  defp target(%{"body_revision_id" => id} = map) do
    with {:ok, rid} <- cast(id), {:ok, root} <- root(map), do: {:ok, {:discussion, rid, root}}
  end

  defp target(_), do: invalid()

  defp root(map) when map_size(map) == 1, do: {:ok, nil}
  defp root(%{"annotation_id" => id} = map) when map_size(map) == 2, do: cast(id)
  defp root(_), do: invalid()

  defp cast(<<_::binary-size(36)>> = id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :bad_request}
    end
  end

  defp cast(_), do: {:error, :bad_request}

  defp invalid,
    do:
      {:error, :validation_error,
       %{upload: ["specify the content type and an exact requirement body target"]}}
end
