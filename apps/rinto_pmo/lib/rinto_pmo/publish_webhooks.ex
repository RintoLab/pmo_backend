defmodule RintoPMO.PublishWebhooks do
  @moduledoc """
  Document publication webhook rules, durable deliveries, and attempt history.
  """

  use RintoPMO, :context

  alias Ecto.Changeset
  alias RintoPMO.PublishWebhooks.{Attempt, Delivery, Destination, Rule, Worker}
  alias RintoPMO.References.{Reference, Web}

  @retention_days 30

  @spec list_rules() :: [Rule.t()]
  def list_rules, do: Repo.all(from rule in Rule, order_by: [asc: rule.name, asc: rule.id])

  @spec get_rule(String.t()) :: {:ok, Rule.t()} | {:error, :not_found}
  def get_rule(id), do: fetch(Rule, id)

  @spec create_rule(map()) :: {:ok, Rule.t()} | {:error, Changeset.t()}
  def create_rule(attrs), do: %Rule{} |> Rule.changeset(attrs) |> Repo.insert()

  @spec update_rule(String.t(), map()) :: {:ok, Rule.t()} | {:error, :not_found | Changeset.t()}
  def update_rule(id, attrs) do
    Repo.transact(fn ->
      with {:ok, rule} <- fetch(Rule, id, "FOR UPDATE") do
        rule |> Rule.changeset(attrs) |> Repo.update()
      end
    end)
  end

  @spec delete_rule(String.t()) :: {:ok, Rule.t()} | {:error, :not_found | Changeset.t()}
  def delete_rule(id) do
    Repo.transact(fn ->
      with {:ok, rule} <- fetch(Rule, id, "FOR UPDATE"), do: Repo.delete(rule)
    end)
  end

  @doc "Enqueues deliveries in the caller's publication transaction."
  @spec enqueue_publication(module(), struct(), struct(), [String.t(), ...]) ::
          :ok | {:error, Changeset.t()}
  def enqueue_publication(repo, document, revision, [_ | _] = accepted_ids) do
    rules =
      Rule
      |> where([rule], rule.enabled and rule.scope == :all)
      |> match_project(document.project_id)
      |> order_by([rule], asc: rule.id)
      |> repo.all()

    # Each newly published revision identifies exactly one business event.
    payload =
      payload(
        revision.id,
        revision.inserted_at,
        false,
        document.project_id,
        document.id,
        revision.id,
        accepted_ids
      )
      |> Map.merge(
        Web.addresses(%Reference{type: "document", key: document.id})
        |> Map.take([:uri, :web_url])
      )

    Enum.reduce_while(rules, :ok, fn rule, :ok ->
      case enqueue(rule, payload) do
        {:ok, _delivery} -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp match_project(query, nil), do: query

  defp match_project(query, project_id) do
    or_where(
      query,
      [rule],
      rule.enabled and rule.scope == :project and rule.project_id == ^project_id
    )
  end

  @spec test_rule(String.t()) :: {:ok, Delivery.t()} | {:error, :not_found | Changeset.t()}
  def test_rule(id) do
    Repo.transact(fn ->
      with {:ok, rule} <- fetch(Rule, id, "FOR SHARE") do
        payload =
          payload(
            UUIDv7.generate(),
            DateTime.utc_now(),
            true,
            rule.project_id,
            UUIDv7.generate(),
            UUIDv7.generate(),
            [UUIDv7.generate()]
          )

        enqueue(rule, payload)
      end
    end)
  end

  @spec list_deliveries(map()) :: {[Delivery.t()], boolean()}
  def list_deliveries(%{page: page, per_page: per_page} = filter) do
    deliveries =
      Delivery
      |> filter_deliveries(filter)
      |> order_by([delivery], desc: delivery.inserted_at, desc: delivery.id)
      |> offset(^((page - 1) * per_page))
      |> limit(^(per_page + 1))
      |> Repo.all()

    {page, tail} = Enum.split(deliveries, per_page)
    {page, tail != []}
  end

  defp filter_deliveries(query, filter) do
    query
    |> maybe_filter(:rule_id, filter[:rule_id])
    |> maybe_filter(:status, filter[:status])
    |> maybe_filter(:test, filter[:test])
  end

  defp maybe_filter(query, _field, nil), do: query
  defp maybe_filter(query, field, value), do: where(query, [row], field(row, ^field) == ^value)

  @spec get_delivery(String.t()) :: {:ok, Delivery.t()} | {:error, :not_found}
  def get_delivery(id) do
    Repo.transact(fn ->
      with {:ok, delivery} <- fetch(Delivery, id, "FOR SHARE") do
        {:ok,
         Repo.preload(delivery, attempts: from(attempt in Attempt, order_by: attempt.number))}
      end
    end)
  end

  @spec retry_delivery(String.t()) :: {:ok, Delivery.t()} | {:error, atom() | Changeset.t()}
  def retry_delivery(id) do
    Repo.transact(fn ->
      with {:ok, delivery} <- fetch(Delivery, id, "FOR UPDATE"),
           :ok <- ensure_failed(delivery),
           {:ok, rule} <- retry_rule(delivery) do
        enqueue_retry(delivery, rule)
      end
    end)
  end

  defp ensure_failed(%Delivery{status: :failed}), do: :ok
  defp ensure_failed(%Delivery{}), do: {:error, :webhook_delivery_not_failed}

  defp retry_rule(delivery) do
    case fetch(Rule, delivery.rule_id, "FOR SHARE") do
      {:ok, rule} when rule.enabled or delivery.test -> {:ok, rule}
      _ -> {:error, :webhook_rule_unavailable}
    end
  end

  defp enqueue_retry(delivery, rule) do
    previous = current_attempt(delivery)

    with {:ok, changed?} <- destination_changed(previous, rule),
         {:ok, delivery} <-
           delivery
           |> Changeset.change(
             status: :queued,
             attempt_count: delivery.attempt_count + 1,
             finished_at: nil
           )
           |> Repo.update(),
         {:ok, _attempt} <- enqueue_attempt(delivery, rule, changed?) do
      {:ok, delivery}
    end
  end

  defp destination_changed(previous, rule) do
    case Destination.open(rule.destination) do
      {:ok, _url} when previous.destination == rule.destination -> {:ok, false}
      {:ok, url} -> {:ok, Destination.open(previous.destination) != {:ok, url}}
      {:error, :destination_unavailable} -> {:error, :webhook_rule_unavailable}
    end
  end

  @doc false
  def begin_attempt(id, job_id) do
    Repo.transact(fn ->
      with {:ok, delivery} <- lock_pending_delivery(id),
           %Attempt{job_id: ^job_id} = attempt <- current_attempt(delivery) do
        start_attempt(delivery, attempt)
      else
        _ -> {:ok, :inactive}
      end
    end)
  end

  defp start_attempt(%Delivery{status: :queued} = delivery, attempt) do
    with {:ok, delivery} <- delivery |> Changeset.change(status: :sending) |> Repo.update(),
         {:ok, attempt} <-
           attempt |> Changeset.change(started_at: DateTime.utc_now()) |> Repo.update() do
      {:ok, {delivery, attempt}}
    end
  end

  defp start_attempt(%Delivery{status: :sending} = delivery, attempt) do
    # Oban recovered a job that may have reached its receiver. Preserve the
    # interrupted attempt and resend from the exact same destination snapshot.
    now = DateTime.utc_now()

    next = %Attempt{
      delivery_id: delivery.id,
      number: attempt.number + 1,
      job_id: attempt.job_id,
      destination: attempt.destination,
      destination_host: attempt.destination_host,
      started_at: now
    }

    with {:ok, _} <-
           attempt
           |> Changeset.change(finished_at: now, error: "worker_interrupted")
           |> Repo.update(),
         {:ok, next} <- Repo.insert(next),
         {:ok, delivery} <-
           delivery |> Changeset.change(attempt_count: next.number) |> Repo.update() do
      {:ok, {delivery, next}}
    end
  end

  @doc false
  def finish_attempt(id, attempt_id, outcome) do
    Repo.transact(fn ->
      with {:ok, delivery} <- lock_pending_delivery(id),
           %Attempt{id: ^attempt_id} = attempt <- current_attempt(delivery) do
        finish(delivery, attempt, outcome)
      else
        _ -> {:ok, :inactive}
      end
    end)
  end

  defp lock_pending_delivery(id) do
    case fetch(Delivery, id, "FOR UPDATE") do
      {:ok, delivery} when delivery.status in [:queued, :sending] -> {:ok, delivery}
      _ -> :inactive
    end
  end

  defp current_attempt(delivery) do
    Repo.get_by!(Attempt, delivery_id: delivery.id, number: delivery.attempt_count)
  end

  defp finish(delivery, attempt, %{status: status} = outcome) do
    now = DateTime.utc_now()
    result = outcome |> Map.delete(:status) |> Map.put(:finished_at, now)

    with {:ok, _} <- attempt |> Changeset.change(result) |> Repo.update() do
      delivery |> Changeset.change(status: status, finished_at: now) |> Repo.update()
    end
  end

  @doc false
  def mark_interrupted_attempts do
    # The queue rescues attempts orphaned by a node restart. If its retry
    # budget is exhausted, or operations removed the job, retain the attempt
    # as a failure that can be retried from the API.
    from(delivery in Delivery,
      join: attempt in assoc(delivery, :attempts),
      on: attempt.number == delivery.attempt_count,
      left_join: job in Oban.Job,
      on: job.id == attempt.job_id,
      where:
        delivery.status in [:queued, :sending] and
          (is_nil(job.id) or job.state in ["cancelled", "discarded", "completed"]),
      select: {delivery.id, attempt.id}
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn {id, attempt_id}, :ok ->
      case finish_attempt(id, attempt_id, %{status: :failed, error: "worker_interrupted"}) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc false
  def prune(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@retention_days, :day)

    from(delivery in Delivery,
      where: delivery.status in [:succeeded, :failed] and delivery.finished_at <= ^cutoff
    )
    |> Repo.delete_all()
  end

  defp enqueue(rule, payload) do
    with {:ok, delivery} <-
           Repo.insert(%Delivery{
             rule_id: rule.id,
             rule_name: rule.name,
             event_id: payload.event_id,
             test: payload.test,
             body: JSON.encode!(payload)
           }),
         {:ok, _attempt} <- enqueue_attempt(delivery, rule, false) do
      {:ok, delivery}
    end
  end

  defp enqueue_attempt(delivery, rule, changed?) do
    with {:ok, job} <- Oban.insert(Worker.new(%{delivery_id: delivery.id})) do
      Repo.insert(%Attempt{
        delivery_id: delivery.id,
        number: delivery.attempt_count,
        job_id: job.id,
        destination: rule.destination,
        destination_host: rule.destination_host,
        destination_changed: changed?
      })
    end
  end

  defp payload(event_id, occurred_at, test?, project_id, document_id, revision_id, proposal_ids) do
    %{
      schema_version: 1,
      event: "document.published",
      event_id: event_id,
      occurred_at: DateTime.to_iso8601(occurred_at),
      test: test?,
      project_id: project_id,
      document_id: document_id,
      revision_id: revision_id,
      accepted_proposal_ids: proposal_ids
    }
  end

  defp fetch(schema, id, lock \\ nil) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         record when not is_nil(record) <- fetch_record(schema, id, lock) do
      {:ok, record}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_record(schema, id, nil), do: Repo.get(schema, id)

  defp fetch_record(schema, id, "FOR UPDATE"),
    do: Repo.one(from row in schema, where: row.id == ^id, lock: "FOR UPDATE")

  defp fetch_record(schema, id, "FOR SHARE"),
    do: Repo.one(from row in schema, where: row.id == ^id, lock: "FOR SHARE")
end
