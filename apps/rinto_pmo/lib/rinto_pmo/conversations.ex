defmodule RintoPMO.Conversations do
  @moduledoc """
  The context for conversations: the *process* layer of collaborative review.

  ## Why this exists separately from annotations

  Annotations carry conclusions; topics store the discussion associated with collaborative review.

  ## What is stored

  A message records its text and refs. The chat runtime and its history live in Multica;
  local topics are kept for explicitly associated document and proposal work.

  Nothing here is editable. A conversation is a record of what happened, so
  there is no message update and no message delete; conversations themselves
  are kept permanently, since they are the only thing that can answer "why was
  this paragraph changed to say that", and the source for associated formal work. Putting one away is archive, not delete: the row stays, it leaves the
  list, and `DELETE /conversations/{id}` is the call that does it.
  """

  use RintoPMO, :context

  alias RintoPMO.Conversations.Behaviour
  alias RintoPMO.Conversations.Conversation
  alias RintoPMO.Conversations.Message
  alias RintoPMO.Conversations.MessageRef
  alias RintoPMO.Links
  alias RintoPMO.Utils

  @behaviour Behaviour

  @doc """
  Lists conversations that have not been archived, most recently created first.

  `filter` takes an optional `:actor_id` and an optional `:document_id`, which
  combine as AND. `:document_id` is a derived filter over `message_refs` -- see
  `filter_by_document/2` -- not a column on the conversation. Archived topics
  are still fetchable by id; they just do not belong in this list.
  """
  @impl true
  def list_conversations(filter) when is_map(filter) do
    Conversation
    |> where([conversation], is_nil(conversation.archived_at) and conversation.mode == :actor)
    |> filter_conversations(filter)
    |> order_by([conversation], desc: conversation.id)
    |> Repo.all()
  end

  @doc """
  Fetches one conversation. Messages are not preloaded; a topic can be long.
  """
  @impl true
  def get_conversation!(id), do: Repo.get!(Conversation, id)

  @doc """
  Starts a topic for document and proposal work.
  """
  @impl true
  def create_conversation(attrs) do
    attrs
    |> Conversation.changeset()
    |> Repo.insert()
  end

  @doc """
  Updates a topic's title or assistant attribution.
  """
  @impl true
  def update_conversation(%Conversation{mode: :chat}, _attrs), do: {:error, :legacy_chat_retired}

  def update_conversation(%Conversation{} = conversation, attrs) do
    conversation
    |> Conversation.update_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Idempotently archives a topic rather than deleting it.

  The row stays: it is still the record of what was said, and `get_conversation!/1`
  still finds it. It leaves every list, and a further turn is refused.
  """
  @impl true
  def archive_conversation(%Conversation{mode: :chat}), do: {:error, :legacy_chat_retired}

  def archive_conversation(%Conversation{} = conversation) do
    conversation
    |> Conversation.archive_changeset()
    |> Repo.update()
  end

  @doc """
  Lists a conversation's messages in order, oldest first, with their refs.

  `opts` accepts `:after_position` and `:limit` for forward paging.
  """
  @impl true
  def list_messages(%Conversation{} = conversation, opts) when is_map(opts) do
    conversation
    |> Ecto.assoc(:messages)
    |> then(fn query ->
      case Map.fetch(opts, :after_position) do
        {:ok, position} -> where(query, [message], message.position > ^position)
        :error -> query
      end
    end)
    |> then(fn query ->
      case Map.fetch(opts, :limit) do
        {:ok, limit} -> limit(query, ^limit)
        :error -> query
      end
    end)
    |> order_by([message], asc: message.position)
    |> Repo.all()
    |> Repo.preload(:refs)
  end

  @doc """
  Fetches one message scoped to its conversation, with refs.
  """
  @impl true
  def get_message!(%Conversation{} = conversation, id) do
    conversation
    |> Ecto.assoc(:messages)
    |> where([message], message.id == ^id)
    |> Repo.one!()
    |> Repo.preload(:refs)
  end

  @doc """
  Appends a message with the next monotonic position, together with its refs.

  `attrs` takes `actor_id`, `role`, `content` and an optional `refs` list of
  the raw ref maps the client sent. Each is stored verbatim as `payload` and
  additionally normalised into indexed columns.

  An archived topic refuses a further turn: putting it away means the
  discussion is over, not that it continues out of sight.
  """
  @impl true
  def append_message(%Conversation{} = conversation, attrs) do
    refs = ref_maps(attrs)

    Repo.transact(fn repo ->
      # Locking the conversation rather than computing max() optimistically:
      # two browser tabs on the same topic would otherwise race to the same
      # position and one insert would lose to the unique index.
      locked =
        Conversation
        |> where([candidate], candidate.id == ^conversation.id)
        |> lock("FOR UPDATE")
        |> repo.one!()

      cond do
        locked.mode == :chat -> {:error, :legacy_chat_retired}
        locked.archived_at -> {:error, :conversation_archived}
        true -> append_locked_message(repo, locked, attrs, refs)
      end
    end)
  end

  @doc """
  Lists the conversations that ever put a given thing in front of the model.

  This is the derived many-to-many the design leans on instead of a join
  table: "which topics discussed this annotation?" is answered from
  `message_refs`, using its `(ref_type, ref_id)` index. Archived topics are
  omitted, the same way they leave the global list.
  """
  @impl true
  def list_conversations_for_ref(ref_type, ref_id) when is_binary(ref_type) do
    Conversation
    |> where([conversation], is_nil(conversation.archived_at))
    |> join(:inner, [conversation], message in assoc(conversation, :messages))
    |> join(:inner, [_conversation, message], ref in assoc(message, :refs))
    |> where([_conversation, _message, ref], ref.ref_type == ^ref_type and ref.ref_id == ^ref_id)
    |> distinct(true)
    |> order_by([conversation], desc: conversation.id)
    |> Repo.all()
  end

  # Refs

  defp ref_maps(attrs) do
    case Map.get(attrs, :refs) || Map.get(attrs, "refs") do
      refs when is_list(refs) -> refs
      _absent -> []
    end
  end

  defp insert_refs(_repo, _message, []), do: {:ok, []}

  defp insert_refs(repo, message, refs) do
    refs
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {ref, position}, {:ok, acc} ->
      attrs =
        ref
        |> normalize_ref()
        |> Map.merge(%{message_id: message.id, position: position})

      case attrs |> MessageRef.changeset() |> repo.insert() do
        {:ok, stored} -> {:cont, {:ok, [stored | acc]}}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
    |> case do
      {:ok, stored} -> {:ok, Enum.reverse(stored)}
      error -> error
    end
  end

  # The normalised columns are best-effort by design. A ref that fails to
  # normalise -- an unknown type, a slug whose project has since been renamed
  # -- still gets stored, because `payload` is what replay needs and dropping
  # the message would lose the turn over a broken index entry.
  # Any ref that names both itself and the document it lives in gets both
  # indexed -- annotations and proposals today, whatever else the document
  # panel grows tomorrow. Keyed off the shape rather than a list of types, so a
  # new document-internal resource is filterable the day it is sent.
  defp normalize_ref(%{"type" => type, "id" => id, "document_id" => document_id} = ref)
       when is_binary(type) do
    %{
      ref_type: type,
      ref_id: cast_id(id),
      ref_document_id: cast_id(document_id),
      payload: ref
    }
  end

  defp normalize_ref(%{"type" => "project", "slug" => slug} = ref) when is_binary(slug) do
    %{ref_type: "project", ref_id: project_id(slug), payload: ref}
  end

  defp normalize_ref(%{"type" => type, "id" => id} = ref) when is_binary(type) do
    %{ref_type: type, ref_id: cast_id(id), payload: ref}
  end

  defp normalize_ref(%{"type" => type} = ref) when is_binary(type) do
    %{ref_type: type, payload: ref}
  end

  defp normalize_ref(ref) when is_map(ref), do: %{ref_type: "unknown", payload: ref}

  # A project ref is keyed by slug, so the indexed id has to be looked up at
  # write time. `payload` keeps the slug either way, so a miss costs the
  # reverse lookup for that ref and nothing else.
  defp project_id(slug) do
    Utils.module(:projects).get_project_by_slug!(slug).id
  rescue
    Ecto.NoResultsError -> nil
  end

  defp cast_id(id) when is_binary(id) do
    case UUIDv7.cast(id) do
      {:ok, cast} -> cast
      :error -> nil
    end
  end

  defp cast_id(_id), do: nil

  # Helpers

  defp filter_conversations(query, filter) do
    Enum.reduce(filter, query, fn
      {:actor_id, actor_id}, query ->
        where(query, [conversation], conversation.actor_id == ^actor_id)

      {:document_id, document_id}, query ->
        filter_by_document(query, document_id)

      {_other, _value}, query ->
        query
    end)
  end

  # A conversation still belongs to no document -- one topic routinely spans
  # several -- so "which topics touched this document?" is derived from what
  # the messages put in front of the model, the same way the reverse lookup is.
  #
  # Two ref shapes count, and both have to: a direct `document` ref, which is
  # what a topic opened from the document panel carries on its first turn, and
  # a document-internal resource (annotation, proposal, whatever comes next)
  # whose `ref_document_id` names the document it lives in. A `project` or
  # `attachment` ref is not one of those -- neither belongs to a document --
  # and is picked up only through the direct ref sent alongside it.
  #
  # `distinct` because a topic that cited the same document five times is one
  # topic. The join stays in SQL: filtering in Elixir would mean loading every
  # conversation in the system to draw one document's sidebar.
  defp filter_by_document(query, document_id) do
    query
    |> join(:inner, [conversation], message in assoc(conversation, :messages))
    |> join(:inner, [_conversation, message], ref in assoc(message, :refs))
    |> where(
      [_conversation, _message, ref],
      (ref.ref_type == "document" and ref.ref_id == ^document_id) or
        ref.ref_document_id == ^document_id
    )
    |> distinct(true)
  end

  defp append_locked_message(repo, locked, attrs, refs) do
    position = next_message_position(repo, locked.id)

    attrs =
      attrs
      |> drop_keys(["refs", "conversation_id", "position"])
      |> Map.merge(%{conversation_id: locked.id, position: position})

    with {:ok, message} <- attrs |> Message.changeset() |> repo.insert(),
         {:ok, stored_refs} <- insert_refs(repo, message, refs) do
      # The `reference#N` pointers a mention UI writes are not `rinto://`, so
      # they are passed over here; what this picks up is a URI written into
      # the prose itself, which is the only way a message can name something
      # its client's mention UI had no entry for.
      Links.sync(repo, "message", message.id, message.content)
      {:ok, %{message | refs: stored_refs}}
    end
  end

  defp next_message_position(repo, conversation_id) do
    Message
    |> where([message], message.conversation_id == ^conversation_id)
    |> select([message], max(message.position))
    |> repo.one()
    |> case do
      nil -> 0
      max_position -> max_position + 1
    end
  end

  defp drop_keys(attrs, keys) do
    Map.drop(attrs, keys ++ Enum.map(keys, &String.to_existing_atom/1))
  end
end
