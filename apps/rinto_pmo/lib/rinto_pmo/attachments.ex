defmodule RintoPMO.Attachments do
  @moduledoc """
  Private attachment storage. Browser image uploads are validated immediately.
  Direct uploads require a storage implementation that can enforce a bounded
  grant and immutable promotion; they become readable only on save.
  """

  use RintoPMO, :context

  alias RintoPMO.Attachments.Attachment
  alias RintoPMO.Attachments.ImageInfo
  alias RintoPMO.Attachments.Key
  alias RintoPMO.Attachments.Lifecycle
  alias RintoPMO.Attachments.Storage

  defmodule Behaviour do
    @moduledoc false

    alias RintoPMO.Attachments.Attachment

    @callback create_attachment(map()) ::
                {:ok, Attachment.t()} | {:error, Ecto.Changeset.t()} | {:error, atom(), map()}
    @callback get_attachment!(String.t()) :: Attachment.t()
    @callback delete_attachment(Attachment.t()) ::
                {:ok, Attachment.t()}
                | {:error, Ecto.Changeset.t()}
                | {:error, :not_found | :attachment_in_use}
                | {:error, atom(), map()}
    @callback read_attachment(Attachment.t()) ::
                {:ok, binary()} | {:error, :not_found} | {:error, atom(), map()}
    @callback download_url(Attachment.t()) ::
                {:ok, String.t(), pos_integer()} | {:error, :not_found} | {:error, atom(), map()}
  end

  @behaviour Behaviour

  @doc """
  Stores an upload and records what it turned out to be.

  `attrs` carries `actor_id`, an optional `filename`, and the bytes as either
  `path` (a file already on disk) or
  `content`.

  The row is written only after S3 accepts the bytes, so a failed write
  leaves no attachment pointing at nothing. The reverse -- bytes with no row --
  is possible and harmless: they are unreferenced and collectable.
  """
  @impl true
  def create_attachment(attrs) when is_map(attrs) do
    with {:ok, bytes} <- source_bytes(attrs),
         :ok <- validate_size(byte_size(bytes)),
         {:ok, info} <- inspect_image(bytes),
         :ok <- validate_dimensions(info) do
      insert_attachment(attrs, bytes, info)
    end
  end

  @doc """
  Fetches ordinary metadata by the REST UUID or an exact suffixed resource key.
  """
  @impl true
  def get_attachment!(id_or_key) do
    case Key.parse(id_or_key) do
      {:ok, {id, nil}} -> Repo.get!(Attachment.ordinary(), id)
      {:ok, {id, extension}} -> Repo.get_by!(Attachment.ordinary(), id: id, extension: extension)
      :error -> raise Ecto.NoResultsError, queryable: Attachment
    end
  end

  @doc """
  Deletes the row and its bytes.

  Roll back the metadata deletion if S3 is unavailable, so it can be retried.
  """
  @impl true
  def delete_attachment(%Attachment{is_dedicated: true}), do: {:error, :not_found}

  def delete_attachment(%Attachment{} = attachment) do
    deletion =
      attachment
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.foreign_key_constraint(:id,
        name: :dedicated_attachment_references_attachment_id_fkey
      )

    result =
      Repo.transaction(fn ->
        with {:ok, deleted} <- Repo.delete(deletion, mode: :savepoint),
             :ok <- Storage.delete(Key.from_record(attachment)) do
          deleted
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:error, %Ecto.Changeset{errors: [id: {_, details}]} = changeset} ->
        if details[:constraint_name] == "dedicated_attachment_references_attachment_id_fkey",
          do: {:error, :attachment_in_use},
          else: {:error, changeset}

      {:error, {:unsupported_capability, capability}} ->
        {:error, :attachment_undeletable,
         %{"reason" => "unsupported_capability", "capability" => to_string(capability)}}

      {:error, reason} when is_atom(reason) ->
        {:error, :attachment_undeletable, %{"reason" => to_string(reason)}}

      other ->
        other
    end
  end

  @doc """
  Reads an attachment's raw bytes.
  """
  @impl true
  def read_attachment(%Attachment{is_dedicated: true}), do: {:error, :not_found}

  def read_attachment(%Attachment{} = attachment) do
    case Storage.read(Key.from_record(attachment)) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, :attachment_unreadable, %{"reason" => to_string(reason)}}
    end
  end

  @doc "Returns a temporary, read-only GET URL for a bound URI or an existing attachment."
  @spec download_url(Attachment.t() | String.t()) ::
          {:ok, String.t(), pos_integer()} | {:error, :not_found} | {:error, atom(), map()}
  @impl true
  def download_url(%Attachment{is_dedicated: true}), do: {:error, :not_found}

  def download_url(%Attachment{} = attachment) do
    case Storage.download_url(Key.from_record(attachment), served_content_type(attachment)) do
      {:ok, _, _} = signed -> signed
      {:error, reason} -> {:error, :attachment_unreadable, %{"reason" => to_string(reason)}}
    end
  end

  def download_url(uri), do: Lifecycle.download_url(uri)

  @doc "Whether the original image-upload path actually inspected this object's bytes."
  @spec validated_image?(Attachment.t()) :: boolean()
  def validated_image?(%Attachment{} = attachment),
    do: is_integer(attachment.width) and is_integer(attachment.height)

  @doc "Safe response type, independent of an unverified direct-upload declaration."
  @spec served_content_type(Attachment.t()) :: String.t()
  def served_content_type(%Attachment{} = attachment) do
    if validated_image?(attachment), do: attachment.mime_type, else: "application/octet-stream"
  end

  @typedoc "Direct-upload instructions. Send the required headers or form fields for the method."
  @type upload_grant :: %{
          required(:method) => String.t(),
          required(:url) => String.t(),
          optional(:headers) => %{String.t() => String.t()},
          optional(:fields) => %{String.t() => String.t()}
        }

  @type upload_application :: %{
          res_key: String.t(),
          uri: String.t(),
          upload: upload_grant(),
          upload_expires_at: DateTime.t(),
          bind_expires_at: DateTime.t()
        }

  @doc "Registers an upload for the supplied authenticated actor and signs one staging upload."
  @spec prepare_upload(map()) ::
          {:ok, upload_application()}
          | {:error,
             Ecto.Changeset.t() | :storage_unavailable | {:unsupported_capability, atom()}}
          | {:error, :bad_request, map()}
  def prepare_upload(attrs) when is_map(attrs) do
    Lifecycle.prepare_upload(attrs, setting(:upload_expires_in), setting(:bind_expires_in))
  end

  @type chat_image_upload_application :: %{
          res_key: String.t(),
          uri: String.t(),
          upload: %{method: String.t(), url: String.t(), headers: %{String.t() => String.t()}},
          upload_expires_at: DateTime.t(),
          bind_expires_at: DateTime.t()
        }

  @doc "Registers a chat image for the authenticated actor and signs one staging PUT."
  @spec prepare_chat_image_upload(String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, chat_image_upload_application()}
          | {:error, Ecto.Changeset.t() | :storage_unavailable}
          | {:error, :bad_request, map()}
  def prepare_chat_image_upload(actor_id, filename, content_type \\ nil) do
    Lifecycle.prepare_chat_image_upload(
      %{actor_id: actor_id, filename: filename, content_type: content_type},
      setting(:upload_expires_in),
      setting(:bind_expires_in)
    )
  end

  @doc """
  Binds new attachment URIs in a content transaction. A body can be passed as
  `{previous, current}` to leave attachments already present in it alone.
  """
  @spec bind_references(Ecto.Repo.t(), [term()]) :: :ok | {:error, {atom(), map()}}
  defdelegate bind_references(repo, texts), to: Lifecycle

  @doc "Reclaims only applications whose binding deadline has passed. Safe to retry."
  @spec cleanup_expired(DateTime.t()) ::
          :ok | {:error, {:attachment_cleanup_failed, pos_integer()}}
  def cleanup_expired(now \\ DateTime.utc_now()), do: Lifecycle.cleanup_expired(now)

  @doc """
  The largest upload accepted, in bytes.
  """
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: setting(:max_bytes)

  @doc """
  The largest edge length accepted, in pixels.
  """
  @spec max_dimension() :: pos_integer()
  def max_dimension, do: setting(:max_dimension)

  defp source_bytes(%{content: content}) when is_binary(content), do: {:ok, content}
  defp source_bytes(%{"content" => content}) when is_binary(content), do: {:ok, content}
  defp source_bytes(%{path: path}) when is_binary(path), do: read_source(path)
  defp source_bytes(%{"path" => path}) when is_binary(path), do: read_source(path)
  defp source_bytes(_attrs), do: {:error, :bad_request, %{"content" => ["is missing"]}}

  # Stat first: an oversize upload should be rejected on its recorded size, not
  # after being pulled into memory to be measured.
  defp read_source(path) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         :ok <- validate_size(size),
         {:ok, bytes} <- File.read(path) do
      {:ok, bytes}
    else
      {:error, :image_too_large, details} -> {:error, :image_too_large, details}
      {:error, reason} -> {:error, :bad_request, %{"content" => [to_string(reason)]}}
    end
  end

  defp validate_size(size) when is_integer(size) do
    limit = max_bytes()

    if size > limit do
      {:error, :image_too_large, %{"byte_size" => size, "limit" => limit}}
    else
      :ok
    end
  end

  defp inspect_image(bytes) do
    case ImageInfo.inspect_bytes(bytes) do
      {:ok, info} ->
        {:ok, info}

      {:error, :unsupported_image} ->
        {:error, :unsupported_image, %{"supported" => ImageInfo.supported_mime_types()}}

      {:error, :corrupt_image} ->
        {:error, :corrupt_image, %{}}
    end
  end

  defp validate_dimensions(%{width: width, height: height}) do
    limit = max_dimension()

    if width > limit or height > limit do
      {:error, :image_too_large, %{"width" => width, "height" => height, "limit" => limit}}
    else
      :ok
    end
  end

  defp insert_attachment(attrs, bytes, info) do
    id = UUIDv7.generate()

    changeset =
      Attachment.changeset(%Attachment{id: id}, %{
        actor_id: attr(attrs, :actor_id),
        filename: attr(attrs, :filename),
        mime_type: info.mime_type,
        byte_size: byte_size(bytes),
        width: info.width,
        height: info.height,
        checksum: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
      })

    if changeset.valid? do
      write_then_insert(id, bytes, info.mime_type, changeset)
    else
      {:error, changeset}
    end
  end

  defp write_then_insert(id, bytes, mime_type, changeset) do
    case Storage.write(id, bytes, mime_type) do
      :ok ->
        case Repo.insert(changeset) do
          {:ok, attachment} ->
            {:ok, attachment}

          {:error, failed} ->
            _ = Storage.delete(id)
            {:error, failed}
        end

      {:error, reason} ->
        {:error, :attachment_unwritable, %{"reason" => to_string(reason)}}
    end
  end

  defp attr(attrs, key) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))
  end

  defp setting(key) do
    :rinto_pmo
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(key)
  end
end
