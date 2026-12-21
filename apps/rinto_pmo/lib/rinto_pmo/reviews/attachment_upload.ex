defmodule RintoPMO.Reviews.AttachmentUpload do
  @moduledoc false

  alias RintoPMO.{Attachments, Repo}
  alias RintoPMO.Reviews.{Authority, Discussion, DraftBook}

  # A grant stages bytes only. It is neither an attachment nor authority to
  # write the draft later. The normal save/discussion transaction binds it.
  def prepare({:web, _, _} = caller, book_id, target, attrs) do
    with {:ok, grant} <- issue(caller, book_id, target, attrs),
         {:ok, _} <- Authority.read(caller) do
      {:ok, grant}
    end
  end

  defp issue(caller, book_id, target, attrs) do
    Repo.transact(fn repo ->
      with {:ok, auth} <- Authority.lock_caller(repo, caller),
           {:ok, _} <- DraftBook.lock_book(repo, book_id),
           :ok <- check_target(repo, auth, book_id, target) do
        prepare_general(Map.put(attrs, :actor_id, auth.actor_id))
      end
    end)
  end

  defp check_target(_repo, _auth, _book, :create), do: :ok

  defp check_target(repo, _auth, book, {:edit, item, base}) do
    with {:ok, item} <- DraftBook.fetch_item(repo, book, item, :lock),
         do: DraftBook.check_attachment_upload(repo, item, base)
  end

  defp check_target(repo, auth, book, {:discussion, item, revision, root}) do
    with {:ok, item} <- DraftBook.fetch_item(repo, book, item, :lock),
         do: Discussion.check_attachment_upload(repo, auth, item, revision, root)
  end

  defp prepare_general(attrs) do
    case Attachments.prepare_upload(attrs) do
      {:error, reason} when is_atom(reason) -> {:error, :storage_unavailable}
      {:error, {:unsupported_capability, _reason}} -> {:error, :storage_unavailable}
      result -> result
    end
  end
end
