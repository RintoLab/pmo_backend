defmodule RintoPMO.Actors do
  @moduledoc """
  The PostgreSQL directory for the installation owner and Multica agents.

  ## Who is calling

  `authenticate/1` resolves the human REST and WebSocket identity. The same
  check is used to manage MCP tokens over HTTP. Business MCP resolves
  a separate per-credential identity in `RintoPMO.MCPCredentials`.

  ## The token is configuration, not data

  One token, agreed in advance, given to the server as `RINTO_TOKEN` and
  written by hand into the configuration of everything that calls it -- the
  editor or browser. Nothing here issues, stores, or hands one out.

  That is what the shape of this system actually is. A token cannot be
  *distributed* from here: every client keeps its own copy in its own config
  file, so a copy in the database would be a fourth place to keep in step with
  the other three rather than the source any of them read. Rotating is the
  same story -- it happens outside, by changing the agreed value and restarting
  what holds it, so there is nothing here to rotate.

  ## And who that makes you

  The token says only "the person this installation belongs to", so
  `get_owner/0` resolves it to the sole human profile in the directory.
  It never authenticates a Multica agent.
  """

  use RintoPMO, :context

  alias RintoPMO.Actors.Actor
  alias RintoPMO.References.{Guard, Web}

  defmodule Behaviour do
    @moduledoc false

    alias RintoPMO.Actors.Actor

    @callback list_actors() :: [Actor.t()]
    @callback get_unique_human() ::
                {:ok, Actor.t()} | {:error, :human_actor_not_found}
    @callback get_actor!(UUIDv7.t()) :: Actor.t()
    @callback create_actor(map()) :: {:ok, Actor.t()} | {:error, Ecto.Changeset.t()}
    @callback update_actor(Actor.t(), map()) ::
                {:ok, Actor.t()} | {:error, Ecto.Changeset.t()}

    # `authenticate/1` and `get_owner/0` are deliberately absent. They are how
    # the system decides whether to answer at all, and are called on the real
    # module everywhere -- a test that could stub out authentication would be
    # testing a build of the application that nobody runs.
  end

  @behaviour Behaviour

  @doc "Lists directory entries, excluding source-less historical references."
  @impl true
  def list_actors do
    directory()
    |> order_by([actor], asc: actor.name, asc: actor.id)
    |> Repo.all()
  end

  @doc "Lists synchronized agents, including archived agents for existing sessions."
  @spec list_multica_agents() :: [Actor.t()]
  def list_multica_agents do
    Actor
    |> where(source: :multica)
    |> order_by([actor], asc: actor.name, asc: actor.id)
    |> Repo.all()
  end

  @doc "Fetches the only human profile, if setup has run."
  @impl true
  def get_unique_human do
    case get_owner() do
      %Actor{} = human -> {:ok, human}
      nil -> {:error, :human_actor_not_found}
    end
  end

  @doc "Fetches a directory entry by id, raising when it does not exist."
  @impl true
  def get_actor!(id), do: Repo.get!(directory(), id)

  @doc "Resolves an explicitly named, available Multica agent for a new proposal."
  @spec fetch_proposal_agent(term()) :: {:ok, Actor.t()} | {:error, :invalid_proposal_agent}
  def fetch_proposal_agent(id) when is_binary(id) and byte_size(id) == 36 do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Actor{} = agent <- Repo.get_by(Actor, id: uuid, source: :multica, enabled: true) do
      {:ok, agent}
    else
      _invalid -> {:error, :invalid_proposal_agent}
    end
  end

  def fetch_proposal_agent(_invalid), do: {:error, :invalid_proposal_agent}

  @doc false
  def lock_active_multica_agent?(id) do
    Repo.one(
      from a in Actor,
        where: a.id == ^id and a.source == :multica and a.enabled and is_nil(a.archived_at),
        select: a.id,
        lock: "FOR SHARE"
    ) != nil
  end

  defp directory, do: where(Actor, [actor], not is_nil(actor.source))

  @doc """
  Creates an actor.
  """
  @impl true
  def create_actor(attrs) do
    attrs = Web.normalize_fields(attrs, [:description])

    Guard.save([], Guard.prose(attrs, [:description]), fn repo ->
      attrs |> Actor.changeset() |> repo.insert()
    end)
  end

  @doc """
  Updates an actor.
  """
  @impl true
  def update_actor(%Actor{} = actor, attrs) do
    attrs = Web.normalize_fields(attrs, [:description])

    Guard.save([], Guard.prose(attrs, [:description], actor), fn repo ->
      actor |> Actor.changeset(attrs) |> repo.update()
    end)
  end

  @doc """
  The person calling, given the token the request carried.

  Three refusals rather than one, because they are three different people's
  problems:

    * `:token_not_configured` -- the server was started without `RINTO_TOKEN`,
      so it has nothing to check against and answers nothing. An operator's
      problem
    * `:unauthorized` -- the token is absent, malformed, or wrong. The caller's
      problem
    * `:human_actor_missing` -- the token is right, but nobody has run
      `mix rinto.actors.setup_human` against this database, so there is no
      person to attribute the request to. An operator's problem again

  Saying which leaks nothing worth keeping: the first and third describe an
  installation that has nothing in it to protect, and the second says only that
  a guess was wrong.

  The comparison is constant time, so the reply does not report how much of a
  guessed token was right.
  """
  @spec authenticate(term()) ::
          {:ok, Actor.t()}
          | {:error, :unauthorized}
          | {:error, :token_not_configured}
          | {:error, :human_actor_missing}
  def authenticate(token) do
    case configured_token() do
      nil -> {:error, :token_not_configured}
      configured -> resolve(configured, token)
    end
  end

  @doc """
  The token this installation answers to, or `nil` if it was given none.

  Configuration, set from `RINTO_TOKEN` in `config/runtime.exs`. A server
  without one is not a server with an open door: `authenticate/1` refuses
  everything, because it has nothing to compare against.
  """
  @spec configured_token() :: String.t() | nil
  def configured_token do
    :rinto_pmo
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:token)
    |> presence()
  end

  @doc "The human this installation belongs to, or `nil` before setup."
  @spec get_owner() :: Actor.t() | nil
  def get_owner, do: Repo.get_by(Actor, source: :human)

  defp resolve(configured, given) when is_binary(given) do
    if secure_equal?(configured, given), do: owner(), else: {:error, :unauthorized}
  end

  defp resolve(_configured, _absent_or_malformed), do: {:error, :unauthorized}

  defp owner do
    case get_owner() do
      nil -> {:error, :human_actor_missing}
      actor -> {:ok, actor}
    end
  end

  # `:crypto.hash_equals/2` refuses binaries of different sizes, so length is
  # checked first. That reveals the configured token's length to somebody
  # guessing, which is worth less than it sounds: the value is chosen by an
  # operator rather than found by search, and a wrong one of the right length
  # is still wrong on its contents.
  defp secure_equal?(configured, given) do
    byte_size(configured) == byte_size(given) and :crypto.hash_equals(configured, given)
  end

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_absent), do: nil
end
