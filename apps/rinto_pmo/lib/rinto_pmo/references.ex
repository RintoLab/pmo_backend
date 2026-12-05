defmodule RintoPMO.References do
  @moduledoc """
  The `rinto://` addressing scheme: what a body of text may point at.

  A reference is written in the text itself, as an ordinary Markdown link whose
  destination happens to be ours:

      见 [上线流程](rinto://document/0193...) 的第二节

  A canonical link is self-contained in both a document body and a Multica
  chat message.

  ## The shape

      rinto://{type}/{key}

  One shape, no exceptions:

      rinto://project/{slug}        rinto://task/{id}
      rinto://requirement/{id}      rinto://draft_book/{id}
      rinto://document/{id}
      rinto://block/{id}            rinto://attachment/{id}
      rinto://annotation/{id}       rinto://proposal/{id}

  **A project is the one type named by something other than its id, and that
  costs it a rename.** A body carries its addresses as written, so a renamed
  slug would leave every `rinto://project/old-slug` already in a document
  pointing at nothing -- and `mix rinto.index.rebuild` could not repair it,
  because it reads the same stale string back out of the bodies it rebuilds
  from. So `RintoPMO.Projects.Project` refuses to change a slug after creation.
  The legible address is bought with that refusal, and it only stays paid for
  as long as the refusal is there.

  Direct attachment keys have a MIME-derived suffix; historical attachment
  keys remain bare UUIDs. Both still index by UUID.

  **Nothing is nested under its parent.** A block's document is not in the URI
  even though a block always has one: `RintoPMO.Links` resolves the parent when
  it indexes the reference and stores it there. The index carries the parent pointer so the address does not
  have to, which leaves every type addressed the same way.

  **`:` never separates the type from the key.** `rinto://block:0193...` parses
  as a host and a port under RFC 3986 -- the identifier is silently truncated at
  the first non-digit and no error is raised. The `//` is kept because it is
  what makes the scheme look like a URL to everything downstream: MDEx
  autolinks a bare one, and a client that already special-cases URL schemes
  needs no new notion to intercept it.

  ## Unknown types parse

  `parse/1` succeeds for a well-formed URI whose type this build does not know,
  and `linkable?/1` then answers false. A body mentioning a kind of thing that does not exist yet should
  still save, and should still render as an ordinary link.

  A *malformed* URI is a different answer -- `:error` -- and so is a known type
  whose key is not shaped like the identifier that type uses. Those are
  mistakes, not futures.
  """

  alias RintoPMO.Attachments.Key, as: AttachmentKey
  alias RintoPMO.Documents.Markdown
  alias RintoPMO.References.Reference

  @scheme "rinto://"

  # The set grows, and growth should not invalidate text already written.
  @type_format ~r/^[a-z][a-z_]*$/

  # A slug is what `RintoPMO.Projects` already accepts. Kept loose on purpose --
  # this checks the shape of an address, not whether the thing exists, which is
  # a separate pass with a database behind it.
  @slug_format ~r/^[a-z0-9][a-z0-9\-_]*$/i

  @typedoc """
  A reference found in a body, with the link text that introduced it.

  `position` counts references, not links: a body whose only `rinto://` link is
  its third link reports it at position 0. Nothing points at these numbers --
  they exist so that two references to one target stay distinguishable and
  ordered.
  """
  @type extracted :: %{
          reference: Reference.t(),
          label: String.t(),
          position: non_neg_integer()
        }

  @typedoc """
  What a type may do.

    * `key` -- whether the URI's second segment is an id or a slug
    * `linkable` -- may be the target of a reference
    * `expandable` -- describes whether this kind carries usable content
    * `searchable` -- has a projection in the search index
  """
  @type capabilities :: %{
          key: :id | :slug,
          linkable: boolean(),
          expandable: boolean(),
          searchable: boolean()
        }

  @types %{
    "project" => %{key: :slug, linkable: true, expandable: true, searchable: true},
    "document" => %{key: :id, linkable: true, expandable: true, searchable: true},
    "block" => %{key: :id, linkable: true, expandable: true, searchable: true},
    "annotation" => %{key: :id, linkable: true, expandable: true, searchable: true},
    "task" => %{key: :id, linkable: true, expandable: true, searchable: true},
    # Requirements are discovered through their list/show APIs, not the vector index.
    "requirement" => %{key: :id, linkable: true, expandable: true, searchable: false},
    # A draft book is read as a directory without expanding its notes.
    "draft_book" => %{key: :id, linkable: true, expandable: true, searchable: false},

    # Two types are linkable without a projection of their own, for opposite
    # reasons. An attachment has almost no text -- a filename -- and embedding
    # it would spend a vector on characters a camera chose; see
    # `RintoPMO.Attachments.Attachment`. A proposal has plenty of text, but is
    # only ever reached through the document it is proposed against, so an
    # independent search hit would offer a target nobody navigates to directly.
    # Both are reached through the body that mentions them.
    "attachment" => %{key: :id, linkable: true, expandable: true, searchable: false},
    "proposal" => %{key: :id, linkable: true, expandable: true, searchable: false}
  }

  @doc """
  The type registry: what each addressable kind of thing may do.
  """
  @spec types() :: %{String.t() => capabilities()}
  def types, do: @types

  @doc """
  Parses a `rinto://` URI.

  Returns `:error` for anything that is not one, for a malformed one, and for a
  known type whose key is not shaped like that type's identifier. Succeeds for
  an unknown type -- see the module documentation.

  ## Examples

      iex> RintoPMO.References.parse("rinto://project/infra")
      {:ok, %RintoPMO.References.Reference{type: "project", key: "infra"}}

      iex> RintoPMO.References.parse("rinto://intel/anything")
      {:ok, %RintoPMO.References.Reference{type: "intel", key: "anything"}}

      iex> RintoPMO.References.parse("https://example.com")
      :error
  """
  @spec parse(String.t()) :: {:ok, Reference.t()} | :error
  def parse(@scheme <> rest) when is_binary(rest) do
    with [type, key] <- String.split(rest, "/"),
         true <- Regex.match?(@type_format, type),
         true <- valid_key?(type, key) do
      {:ok, %Reference{type: type, key: canonical_key(type, key)}}
    else
      _no -> :error
    end
  end

  def parse(uri) when is_binary(uri), do: :error

  @doc """
  Renders a reference back to its URI.

  ## Examples

      iex> RintoPMO.References.to_uri(%RintoPMO.References.Reference{type: "task", key: "abc"})
      "rinto://task/abc"
  """
  @spec to_uri(Reference.t()) :: String.t()
  def to_uri(%Reference{type: type, key: key}), do: @scheme <> type <> "/" <> key

  @doc """
  Finds every `rinto://` reference in a Markdown body, in document order.

  Ordinary links and attachment images count. Links that are not references
  and anything in a code block are skipped.

  ## Examples

      iex> id = "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c1d"
      iex> RintoPMO.References.extract("[a](rinto://task/\#{id}) and [b](https://x.test)")
      {:ok, [%{reference: %RintoPMO.References.Reference{type: "task", key: "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c1d"},
               label: "a", position: 0}]}
  """
  @spec extract(String.t()) :: {:ok, [extracted()]} | {:error, term()}
  def extract(markdown) when is_binary(markdown) do
    with {:ok, links} <- Markdown.links(markdown, &String.starts_with?(&1, "rinto://attachment/")) do
      extracted =
        links
        |> Enum.flat_map(fn link ->
          case parse(link.url) do
            {:ok, reference} -> [%{reference: reference, label: link.label}]
            :error -> []
          end
        end)
        |> Enum.with_index()
        |> Enum.map(fn {found, position} -> Map.put(found, :position, position) end)

      {:ok, extracted}
    end
  end

  @doc """
  Whether this reference may be indexed and resolved.

  False for a type this build does not know, which is how an unknown type ends
  up stored in the text, rendered as a plain link, and absent from the index.
  """
  @spec linkable?(Reference.t()) :: boolean()
  def linkable?(%Reference{type: type}), do: capability(type, :linkable)

  @doc """
  Whether this reference's target was classified as expandable.
  """
  @spec expandable?(Reference.t()) :: boolean()
  def expandable?(%Reference{type: type}), do: capability(type, :expandable)

  @doc """
  Whether this type is projected into the search index.
  """
  @spec searchable?(Reference.t()) :: boolean()
  def searchable?(%Reference{type: type}), do: capability(type, :searchable)

  @doc """
  The reference's key when its type is addressed by id, otherwise `nil`.
  """
  @spec id(Reference.t()) :: String.t() | nil
  def id(%Reference{type: "attachment", key: key}), do: AttachmentKey.id(key)
  def id(%Reference{type: type, key: key}), do: if(key_kind(type) == :id, do: key)

  @doc """
  The reference's key when its type is addressed by slug, otherwise `nil`.
  """
  @spec slug(Reference.t()) :: String.t() | nil
  def slug(%Reference{type: type, key: key}), do: if(key_kind(type) == :slug, do: key)

  defp capability(type, name) do
    case Map.fetch(@types, type) do
      {:ok, capabilities} -> Map.fetch!(capabilities, name)
      :error -> false
    end
  end

  defp key_kind(type) do
    case Map.fetch(@types, type) do
      {:ok, %{key: kind}} -> kind
      :error -> nil
    end
  end

  # An unknown type has no declared key, so there is nothing to check it
  # against and the address is taken as written.
  defp canonical_key("attachment", key) do
    {:ok, {id, extension}} = AttachmentKey.parse(key)
    AttachmentKey.format(id, extension)
  end

  defp canonical_key(_type, key), do: key

  defp valid_key?("attachment", key), do: match?({:ok, _}, AttachmentKey.parse(key))

  defp valid_key?(type, key) do
    case key_kind(type) do
      :id -> match?({:ok, _uuid}, Ecto.UUID.cast(key))
      :slug -> Regex.match?(@slug_format, key)
      nil -> key != ""
    end
  end
end
