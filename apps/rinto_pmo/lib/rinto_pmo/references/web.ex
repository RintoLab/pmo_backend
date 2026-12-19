defmodule RintoPMO.References.Web do
  @moduledoc "Stable public addresses and the exact current-page mappings for PMO references."

  alias RintoPMO.Documents.Markdown
  alias RintoPMO.References
  alias RintoPMO.References.{Reference, Resolver}

  @types ~w(document block annotation proposal requirement draft_book)
  @type_format ~r/\A[a-z][a-z_]*\z/

  @type error :: :not_convertible | :not_found | :reference_origin_not_configured
  @type convert_error ::
          :reference_origin_not_configured | :invalid_link_address | :unsupported_link_type
  @type link_pair :: %{
          type: String.t(),
          id: String.t(),
          uri: String.t(),
          web_url: String.t()
        }

  @doc "Pure format conversion between a canonical URI, a stable HTTPS link, and exact PMO pages."
  @spec convert(String.t()) :: {:ok, link_pair()} | {:error, convert_error()}
  def convert(input) when is_binary(input) do
    with {:ok, origin} <- origin(),
         {:ok, ref} <- parse_convertible(input, origin) do
      {:ok, addresses(ref, origin)}
    end
  end

  @doc "Returns the current same-origin page path for an exact stable reference."
  @spec location(String.t(), String.t()) :: {:ok, String.t()} | {:error, error()}
  def location(type, id) do
    with {:ok, _origin} <- origin(),
         {:ok, ref, nil} <- identify_parts(type, id),
         {:ok, target} <- target(ref, nil) do
      {:ok, page(ref, target.document_id)}
    end
  end

  @doc "Links for a known, already-persisted primary resource (e.g. an event snapshot)."
  @spec addresses(Reference.t()) :: map()
  def addresses(%Reference{type: type} = ref) when type in @types do
    case origin() do
      {:ok, origin} -> addresses(ref, origin)
      {:error, :reference_origin_not_configured} -> %{uri: References.to_uri(ref)}
    end
  end

  def addresses(%Reference{}), do: %{}

  @doc "Normalize Markdown links and pasted URLs recognized by the same rules as resolve/1."
  @spec normalize(term()) :: term()
  def normalize(markdown) when is_binary(markdown) do
    with {:ok, origin} <- origin(),
         true <- String.contains?(markdown, "://") do
      Markdown.rewrite_links(markdown, &internalize(&1, origin))
    else
      _ -> markdown
    end
  end

  def normalize(value), do: value

  @doc "Normalize the explicitly selected prose fields without changing the input key format."
  @spec normalize_fields(map(), [atom()]) :: map()
  def normalize_fields(attrs, keys) do
    Enum.reduce(keys, attrs, fn key, acc ->
      string_key = Atom.to_string(key)

      cond do
        Map.has_key?(acc, key) -> Map.update!(acc, key, &normalize/1)
        Map.has_key?(acc, string_key) -> Map.update!(acc, string_key, &normalize/1)
        true -> acc
      end
    end)
  end

  @doc false
  def parse_origin(input) when is_binary(input) do
    case URI.new(input) do
      {:ok, %URI{scheme: "https", host: host, port: port, path: path} = uri}
      when is_binary(host) and host != "" and port in 1..65_535 and path in [nil, "", "/"] and
             is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) ->
        {:ok, %URI{uri | path: nil, host: String.downcase(host, :ascii)}}

      _ ->
        {:error, :invalid_origin}
    end
  end

  defp origin do
    case Application.get_env(:rinto_pmo, :reference_origin) do
      nil -> {:error, :reference_origin_not_configured}
      origin -> {:ok, origin}
    end
  end

  defp addresses(ref, %URI{} = origin) do
    %{
      type: ref.type,
      id: ref.key,
      uri: References.to_uri(ref),
      web_url: URI.to_string(%URI{origin | path: "/r/#{ref.type}/#{ref.key}"})
    }
  end

  defp parse_convertible("rinto://" <> rest, _origin) do
    case String.split(rest, "/") do
      [type, raw_id] -> convert_typed(type, raw_id)
      _ -> {:error, :invalid_link_address}
    end
  end

  defp parse_convertible("https://" <> _ = input, origin) do
    case local_https(input, origin) do
      {:ok, uri} -> convert_https(uri)
      {:error, _} -> {:error, :invalid_link_address}
    end
  end

  defp parse_convertible(_input, _origin), do: {:error, :invalid_link_address}

  defp convert_https(%URI{path: "/r/" <> path, query: nil}) do
    case String.split(path, "/") do
      [type, raw_id] -> convert_typed(type, raw_id)
      _ -> {:error, :invalid_link_address}
    end
  end

  defp convert_https(%URI{path: "/documents/" <> path, query: query}) do
    case {String.split(path, "/"), query} do
      {[raw_id], nil} -> convert_page("document", raw_id)
      {[raw_doc], "block=" <> raw_id} -> convert_page("block", raw_id, raw_doc)
      {[raw_doc], "annotation=" <> raw_id} -> convert_page("annotation", raw_id, raw_doc)
      {[raw_doc, "proposals", raw_id], nil} -> convert_page("proposal", raw_id, raw_doc)
      _ -> {:error, :invalid_link_address}
    end
  end

  defp convert_https(%URI{path: "/requirements/" <> raw_id, query: nil}),
    do: convert_page("requirement", raw_id)

  defp convert_https(%URI{path: "/draft-books/" <> raw_id, query: nil}),
    do: convert_page("draft_book", raw_id)

  defp convert_https(_uri), do: {:error, :invalid_link_address}

  defp convert_typed(type, raw_id) do
    with {:ok, id} <- uuid(raw_id),
         true <- Regex.match?(@type_format, type) do
      if type in @types do
        {:ok, %Reference{type: type, key: id}}
      else
        {:error, :unsupported_link_type}
      end
    else
      _ -> {:error, :invalid_link_address}
    end
  end

  defp convert_page(type, raw_id, raw_parent \\ nil) do
    with {:ok, id} <- uuid(raw_id),
         {:ok, _parent} <- maybe_uuid(raw_parent) do
      {:ok, %Reference{type: type, key: id}}
    else
      :error -> {:error, :invalid_link_address}
    end
  end

  defp identify("rinto://" <> _ = input, _origin) do
    case References.parse(input) do
      {:ok, %Reference{type: type, key: key}} -> identify_parts(type, key)
      :error -> {:error, :not_convertible}
    end
  end

  defp identify(input, origin) do
    with {:ok, uri} <- local_https(input, origin), do: page_identity(uri)
  end

  @doc "Checks the configured HTTPS origin without fetching or resolving the URL."
  @spec local_https(String.t()) :: {:ok, URI.t()} | {:error, error()}
  def local_https(input) do
    with {:ok, origin} <- origin(), do: local_https(input, origin)
  end

  defp local_https(input, origin) do
    with {:ok, %URI{scheme: "https", host: host, port: port, userinfo: nil, fragment: nil} = uri}
         when is_binary(host) and port == origin.port <- URI.new(input),
         true <- String.downcase(host, :ascii) == origin.host do
      {:ok, uri}
    else
      _ -> {:error, :not_convertible}
    end
  end

  @doc "Identifies a stable link or exact page path after its origin has been validated."
  @spec page_identity(URI.t()) :: {:ok, Reference.t(), String.t() | nil} | {:error, error()}
  def page_identity(%URI{path: "/r/" <> path, query: nil}) do
    case String.split(path, "/") do
      [type, id] -> identify_parts(type, id)
      _ -> {:error, :not_convertible}
    end
  end

  def page_identity(%URI{path: "/documents/" <> path, query: query}) do
    case {String.split(path, "/"), query} do
      {[id], nil} -> identify_parts("document", id)
      {[doc], "block=" <> id} -> identify_parts("block", id, doc)
      {[doc], "annotation=" <> id} -> identify_parts("annotation", id, doc)
      {[doc, "proposals", id], nil} -> identify_parts("proposal", id, doc)
      _ -> {:error, :not_convertible}
    end
  end

  def page_identity(%URI{path: "/requirements/" <> id, query: nil}),
    do: identify_parts("requirement", id)

  def page_identity(%URI{path: "/draft-books/" <> id, query: nil}),
    do: identify_parts("draft_book", id)

  def page_identity(_uri), do: {:error, :not_convertible}

  defp identify_parts(type, id, parent \\ nil)

  defp identify_parts(type, id, parent) when type in @types do
    with {:ok, id} <- uuid(id), {:ok, parent} <- maybe_uuid(parent) do
      {:ok, %Reference{type: type, key: id}, parent}
    else
      :error -> {:error, :not_convertible}
    end
  end

  defp identify_parts(_type, _id, _parent), do: {:error, :not_convertible}

  defp uuid(id) when byte_size(id) == 36, do: Ecto.UUID.cast(id)
  defp uuid(_id), do: :error
  defp maybe_uuid(nil), do: {:ok, nil}
  defp maybe_uuid(id), do: uuid(id)

  defp target(ref, parent) do
    {:ok, [found]} = Resolver.resolve([References.to_uri(ref)])

    case found do
      %{state: :ok, document_id: owner} when is_nil(parent) or owner == parent -> {:ok, found}
      %{state: :ok} -> {:error, :not_convertible}
      %{state: :broken} -> {:error, :not_found}
    end
  end

  defp internalize("rinto://" <> _ = input, _origin), do: input

  defp internalize(input, origin) do
    case identify(input, origin) do
      # A stable address is identifiable even if deleted. Guard must see it.
      {:ok, ref, nil} ->
        References.to_uri(ref)

      {:ok, ref, parent} ->
        if match?({:ok, _}, target(ref, parent)), do: References.to_uri(ref), else: input

      {:error, _} ->
        input
    end
  end

  defp page(%Reference{type: "document", key: id}, _), do: "/documents/#{id}"

  defp page(%Reference{type: type, key: id}, doc) when type in ["block", "annotation"],
    do: "/documents/#{doc}?#{type}=#{id}"

  defp page(%Reference{type: "proposal", key: id}, doc), do: "/documents/#{doc}/proposals/#{id}"
  defp page(%Reference{type: "requirement", key: id}, _), do: "/requirements/#{id}"
  defp page(%Reference{type: "draft_book", key: id}, _), do: "/draft-books/#{id}"
end
