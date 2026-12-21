defmodule RintoPMOWeb.V1.DraftBookUploadController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Reviews.AttachmentUpload
  alias RintoPMOWeb.Plugs.ActorToken

  def create(conn, _params) do
    with {:ok, book_id} <- uuid(conn.path_params["id"]),
         {:ok, target, attrs} <- input(conn.body_params),
         {:ok, grant} <-
           AttachmentUpload.prepare(ActorToken.draft_book_caller(conn), book_id, target, attrs) do
      conn |> put_status(:created) |> json(%{data: grant})
    end
  end

  defp input(%{"content_type" => type, "target" => target} = params) when is_binary(type) do
    filename = Map.get(params, "filename", "")

    with true <-
           is_binary(filename) and Map.keys(params) -- ~w(content_type filename target) == [],
         {:ok, target} <- target(target) do
      {:ok, target, %{content_type: type, filename: params["filename"]}}
    else
      _ -> invalid_input()
    end
  end

  defp input(_), do: invalid_input()

  defp target(target) when target == %{}, do: {:ok, :create}

  defp target(%{"document_id" => id, "base_version" => base} = target)
       when map_size(target) == 2 and is_integer(base) and base > 0 do
    with {:ok, item} <- uuid(id), do: {:ok, {:edit, item, base}}
  end

  defp target(%{"document_id" => id, "revision_id" => version} = target) do
    with {:ok, item} <- uuid(id),
         {:ok, revision} <- uuid(version),
         {:ok, root} <- discussion_root(target),
         do: {:ok, {:discussion, item, revision, root}}
  end

  defp target(_), do: invalid_input()

  defp discussion_root(target) when map_size(target) == 2, do: {:ok, nil}
  defp discussion_root(%{"annotation_id" => id} = target) when map_size(target) == 3, do: uuid(id)
  defp discussion_root(_), do: invalid_input()

  defp uuid(<<_::binary-size(36)>> = id) do
    case Ecto.UUID.cast(id) do
      {:ok, canonical} -> {:ok, canonical}
      :error -> {:error, :bad_request}
    end
  end

  defp uuid(_), do: {:error, :bad_request}

  defp invalid_input do
    {:error, :validation_error,
     %{upload: ["send content_type, optional filename, and a valid DraftBook target"]}}
  end
end
