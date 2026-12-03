defmodule RintoPMO.Documents.Session do
  @moduledoc """
  An open editing session on one document.

  Independent candidates for one document share this process. Competing changes
  are resolved by human review, not by a session owner.

  ## What it holds: nothing

  `RintoPMO.Documents.BlockProposal` rows are the truth, and this process
  deliberately caches none of them. What it provides is serialisation -- one
  document's edits go through one process, in order -- and every call reads
  current state.

  A cached view was tried and removed: every `RintoPMO.Documents` function here
  re-reads the latest revision under its own lock, so the cache was never read
  and its only possible contribution was going stale. The design allows for
  caching later; if it comes back it should be measured first, and ETS is the
  likelier home. A caller reaching for `RintoPMO.Documents` directly is
  therefore not cheating -- it is only giving up the ordering.

  Callers are expected to have loaded the document already (every controller
  does, to answer 404), so a session does not re-check that it exists.
  """

  use GenServer

  alias RintoPMO.Documents
  alias RintoPMO.Documents.Document

  @registry __MODULE__.Registry

  @type option :: {:document_id, UUIDv7.t()}

  # Public API

  @doc """
  Starts a session for a document. Prefer `RintoPMO.Documents.Session.Supervisor.start_session/1`.
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts) do
    document_id = Keyword.fetch!(opts, :document_id)
    GenServer.start_link(__MODULE__, opts, name: via(document_id))
  end

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}
  end

  @doc "Submit a block proposal against the named base revision."
  def propose(document_id, block_id, base_revision_id, content, agent_id) do
    call(document_id, {:propose, block_id, base_revision_id, content, agent_id})
  end

  @doc """
  Lists the pairs of live proposals that cannot both stand.
  """
  @spec contentions(UUIDv7.t()) ::
          {:ok, [Documents.Behaviour.contention()]} | {:error, :not_found}
  def contentions(document_id), do: call(document_id, :contentions)

  @doc """
  Chooses one candidate over the ones competing with it.

  Settling the argument, not publishing the change: the winner stays live and
  still has to be published, and the candidates it beat stay live too.
  """
  @spec adopt(UUIDv7.t(), UUIDv7.t(), UUIDv7.t(), UUIDv7.t()) ::
          {:ok, Documents.Behaviour.proposal_detail()}
          | {:error, Ecto.Changeset.t()}
          | {:error, atom(), map()}
  def adopt(document_id, proposal_id, base_revision_id, actor_id) do
    call(document_id, {:adopt, proposal_id, base_revision_id, actor_id})
  end

  @doc """
  Turns the chosen proposals into a revision.

  A commit spanning several documents is several revisions -- `document_revisions`
  belongs to one document -- so the layer above calls this on each session
  inside one transaction. There is no cross-document commit record.
  """
  @spec commit(UUIDv7.t(), map()) ::
          {:ok, Documents.DocumentRevision.t()}
          | {:error, Ecto.Changeset.t()}
          | {:error, atom(), map()}
  def commit(document_id, attrs), do: call(document_id, {:commit, attrs})

  @doc """
  Ends the session. The proposals stay in the database.
  """
  @spec discard(UUIDv7.t()) :: :ok
  def discard(document_id) do
    case whereis(document_id) do
      {:ok, pid} -> GenServer.stop(pid, :normal, 5_000)
      :error -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Returns whether a document currently has an open session.
  """
  @spec open?(UUIDv7.t()) :: boolean()
  def open?(document_id) do
    case whereis(document_id) do
      {:ok, pid} -> Process.alive?(pid)
      :error -> false
    end
  end

  # GenServer

  @impl true
  def init(opts) do
    # No database access here: it would block the supervisor starting this, and
    # there is nothing to load. Only the id is needed, since every context
    # function re-reads current state under its own lock.
    {:ok, %{document: %Document{id: Keyword.fetch!(opts, :document_id)}}}
  end

  @impl true
  def handle_call({:propose, block_id, base_revision_id, content, agent_id}, _from, state) do
    result =
      Documents.propose_block(state.document, %{
        block_id: block_id,
        base_revision_id: base_revision_id,
        content: content,
        agent_id: agent_id
      })

    {:reply, result, state}
  end

  def handle_call(:contentions, _from, state) do
    {:reply, {:ok, Documents.contentions(state.document)}, state}
  end

  def handle_call({:adopt, proposal_id, base_revision_id, actor_id}, _from, state) do
    {:reply, Documents.adopt_proposal(state.document, proposal_id, base_revision_id, actor_id),
     state}
  end

  def handle_call({:commit, attrs}, _from, state) do
    {:reply, Documents.commit_proposals(state.document, attrs), state}
  end

  # Helpers

  defp call(document_id, request) do
    case whereis(document_id) do
      {:ok, pid} -> GenServer.call(pid, request)
      :error -> {:error, :not_found}
    end
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] -> {:error, :not_found}
  end

  defp whereis(document_id) do
    case Registry.lookup(@registry, document_id) do
      [{pid, _value}] -> {:ok, pid}
      [] -> :error
    end
  end

  defp via(document_id), do: {:via, Registry, {@registry, document_id}}
end
