defmodule RintoPMO.References.Guard do
  @moduledoc """
  Refuses a body whose `rinto://` references point at nothing.

  ## Why this is worth a refusal rather than a warning

  Addresses are bare UUIDs. Nobody types one correctly from memory, and the
  agent skills say so -- but a body with a mistyped address **saves without
  complaint** and renders as a dead link nobody notices until a reader follows
  it. The failure is silent, which is the argument for making it loud at the
  only moment somebody can still fix it.

  There is no legitimate reading of a dangling address here, unlike a wiki
  where linking to an unwritten page is how pages get started: an address comes
  from search or from the call that created the thing, so one that resolves to
  nothing is a typo every time.

  ## Where it does not apply

  **Messages.** A chat message is a person or a model thinking out loud, and
  refusing to send one over a mistyped link would be the wrong trade -- the
  conversation matters more than the index. Its references are still extracted;
  the broken one simply does not become a link.
  """

  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.Lifecycle
  alias RintoPMO.References.{Proposals, Resolver}
  alias RintoPMO.Repo

  @doc """
  Checks existing reference rules and binds pending attachments in the same
  transaction as the content write. Extra prose fields can bind attachments
  without introducing the generic existence check for other resource types.
  """
  def save(checked, extra \\ [], save) do
    Repo.transact(fn repo ->
      with :ok <- bind_and_check(repo, checked, extra) do
        save.(repo)
      end
    end)
    |> unwrap_error()
  end

  @doc false
  def bind_and_check(repo, checked, extra \\ []) do
    with :ok <- Proposals.bind(repo, Enum.map(checked ++ extra, &current_body/1)),
         :ok <- Attachments.bind_references(repo, checked ++ extra),
         :ok <- check_all(Enum.map(checked, &current_body/1), ["attachment"]) do
      :ok
    else
      {:error, code, details} -> {:error, {code, details}}
      error -> error
    end
  end

  @doc false
  def prose(attrs, fields, previous \\ %{}) do
    Enum.map(fields, fn field ->
      {Map.get(previous, field), Map.get(attrs, field, Map.get(attrs, Atom.to_string(field)))}
    end)
  end

  @doc false
  def resolution_preview(repo, changed, actor_id) do
    with :ok <- check_all(Enum.map(changed, &current_body/1), ["attachment"]),
         do: Lifecycle.resolution_snapshot(repo, changed, actor_id)
  end

  @doc false
  def bind_resolution_and_check(repo, changed, actor_id, expected) do
    with :ok <- check_all(Enum.map(changed, &current_body/1), ["attachment"]),
         :ok <- Proposals.bind(repo, Enum.map(changed, &current_body/1)),
         :ok <- Lifecycle.bind_resolution_references(repo, changed, actor_id, expected) do
      :ok
    else
      {:error, code, details} -> {:error, {code, details}}
      error -> error
    end
  end

  defp current_body({_previous, current}), do: current
  defp current_body(current), do: current

  @doc false
  def unwrap_error({:error, {code, details}}) when is_atom(code) and is_map(details),
    do: {:error, code, details}

  def unwrap_error(result), do: result

  @doc """
  Returns `:ok`, or the refusal shape `RintoPMOWeb.FallbackController` renders.
  """
  @spec check(String.t() | nil) :: :ok | {:error, :unresolvable_references, map()}
  def check(text), do: check_all([text])

  @doc "Checks preview prose without applying save-time attachment rules."
  def check_preview(text), do: check_all([text], ["attachment"])

  @doc """
  Checks several bodies at once, answering every bad address across all of them.

  A revision carries one body per block it touches, and a caller told about the
  first bad address would fix it and be refused again for the second.
  """
  @spec check_all([String.t() | nil], [String.t()]) ::
          :ok | {:error, :unresolvable_references, map()}
  def check_all(texts, excluded_types \\ []) when is_list(texts) do
    texts
    |> Enum.flat_map(fn text ->
      case Resolver.validate(text, excluded_types) do
        :ok -> []
        {:error, uris} -> uris
      end
    end)
    |> Enum.uniq()
    |> case do
      [] -> :ok
      uris -> {:error, :unresolvable_references, %{uris: uris}}
    end
  end
end
