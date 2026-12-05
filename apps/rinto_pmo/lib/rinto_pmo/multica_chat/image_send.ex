defmodule RintoPMO.MulticaChat.ImageSend do
  @moduledoc """
  Protects the private image snapshot before an external send. Only the caller
  that commits a new reservation gets to send; recovery can read a receipt or
  replay a local bind, never write another Multica message.
  """

  use RintoPMO, :context

  require Logger

  alias RintoPMO.Attachments.ChatImages
  alias RintoPMO.MulticaChat.{Client, ImageRecoveryWorker, ImageSubmission}

  @definite_rejections ImageSubmission.definite_rejections()

  def send(actor_id, session_id, submission_id, content) do
    with {:ok, session} <- uuid(session_id),
         {:ok, id} <- uuid(submission_id),
         {:ok, keys} <- ChatImages.keys(content) do
      attrs = %{
        id: id,
        session_id: session,
        actor_id: actor_id,
        content_hash: :crypto.hash(:sha256, content)
      }

      case prepare(attrs, keys) do
        {:ok, :plain} -> Client.send_message(session, content, id)
        {:ok, {:new, intent}} -> dispatch(intent, content)
        {:ok, {:existing, intent}} -> send_result(intent)
        {:error, %Ecto.Changeset{}} -> {:error, :image_submission_unavailable}
        error -> error
      end
    end
  end

  def status(actor_id, session_id, submission_id) do
    with {:ok, session} <- uuid(session_id),
         {:ok, id} <- uuid(submission_id),
         %ImageSubmission{} = intent <-
           Repo.get_by(ImageSubmission, id: id, session_id: session, actor_id: actor_id) do
      {:ok, status_payload(intent)}
    else
      nil -> {:error, :submission_not_found}
      error -> error
    end
  end

  defp prepare(attrs, keys) do
    durable(fn ->
      Repo.transact(&prepare_submission(&1, attrs, keys), timeout: :infinity)
    end)
  end

  defp prepare_submission(repo, attrs, keys) do
    case repo.get(ImageSubmission, attrs.id) do
      nil -> reserve(repo, attrs, keys)
      intent -> existing(intent, attrs)
    end
  end

  defp reserve(repo, attrs, keys) do
    uploads = ChatImages.lock_uploads(repo, keys)

    # Recheck after waiting for the upload locks. The first request may
    # have committed the same submission while this one was waiting.
    case repo.get(ImageSubmission, attrs.id) do
      nil ->
        case ChatImages.pending(repo, keys, uploads) do
          {:ok, []} -> {:ok, :plain}
          {:ok, pending} -> insert_intent(repo, attrs, pending)
          error -> error
        end

      intent ->
        existing(intent, attrs)
    end
  end

  defp insert_intent(repo, attrs, pending) do
    now = DateTime.utc_now()

    row =
      Map.merge(attrs, %{
        state: :pending,
        image_ids: Enum.map(pending, & &1.id),
        inserted_at: now,
        updated_at: now
      })

    case repo.insert_all(ImageSubmission, [row], on_conflict: :nothing, returning: true) do
      {1, [intent]} ->
        with :ok <- ChatImages.reserve(repo, pending, intent.actor_id, intent.id),
             {:ok, _job} <-
               Oban.insert(ImageRecoveryWorker.new(%{id: intent.id}, schedule_in: 15)) do
          {:ok, {:new, intent}}
        end

      {0, []} ->
        existing(repo.get!(ImageSubmission, attrs.id), attrs)
    end
  end

  defp existing(intent, attrs) do
    if Map.take(intent, [:id, :session_id, :actor_id, :content_hash]) == attrs do
      {:ok, {:existing, intent}}
    else
      {:error, :conflict}
    end
  end

  defp dispatch(intent, content) do
    case Client.send_message(intent.session_id, content, intent.id) do
      {:ok, receipt} ->
        if valid_receipt?(receipt), do: acknowledge(intent, receipt), else: send_result(intent)

      {:error, reason} when reason in @definite_rejections ->
        # If this write fails, keep the protected pending intent. Do not give
        # a client license to create a replacement while its result is unknown.
        case reject(intent.id, reason) do
          {:ok, state} -> send_result(state)
          {:error, _} -> send_result(intent)
        end

      {:error, _uncertain} ->
        send_result(intent)
    end
  end

  defp acknowledge(intent, receipt) do
    case record_acceptance(intent.id, receipt) do
      {:ok, saved} ->
        case bind(saved.id) do
          {:ok, bound} -> send_result(bound)
          {:error, _} -> send_result(saved)
        end

      {:error, _} ->
        # Multica acknowledged, but the durable pending intent still needs
        # its read-only receipt. Report the known result without implying bind.
        send_result(%{intent | state: :accepted, receipt: receipt})
    end
  end

  def reconcile(id) do
    case Repo.get(ImageSubmission, id) do
      %ImageSubmission{state: :pending} = intent -> recover_receipt(intent)
      %ImageSubmission{state: :accepted} -> bind_for_worker(id)
      _terminal_or_missing -> :ok
    end
  end

  defp recover_receipt(intent) do
    fingerprint = Base.encode16(intent.content_hash, case: :lower)

    case Client.submission_receipt(intent.session_id, intent.id, fingerprint) do
      {:ok, receipt} when is_map(receipt) ->
        case record_acceptance(intent.id, receipt) do
          {:ok, _} -> bind_for_worker(intent.id)
          {:error, _} -> {:snooze, 30}
        end

      {:error, :not_configured} ->
        {:snooze, 300}

      _absent_or_unreachable ->
        # A miss can race the original commit. There is never a POST here,
        # and a miss is not authority to release protected images.
        {:snooze, 30}
    end
  end

  defp bind_for_worker(id) do
    case bind(id) do
      {:ok, _} -> :ok
      {:error, _} -> {:snooze, 30}
    end
  end

  defp record_acceptance(id, receipt), do: transition(id, &accept(&1, &2, receipt))

  defp accept(repo, %{state: :pending} = intent, receipt),
    do: repo.update(Ecto.Changeset.change(intent, state: :accepted, receipt: receipt))

  defp accept(
         _repo,
         %{state: state, receipt: %{"message_id" => message, "task_id" => task}} = intent,
         %{"message_id" => message, "task_id" => task}
       )
       when state in [:accepted, :bound],
       do: {:ok, intent}

  defp accept(_repo, _intent, _receipt), do: {:error, :conflict}

  defp bind(id), do: transition(id, &bind_accepted/2)

  defp bind_accepted(repo, %{state: :accepted} = intent) do
    with :ok <- ChatImages.bind(repo, intent.id, intent.image_ids) do
      repo.update(Ecto.Changeset.change(intent, state: :bound))
    end
  end

  defp bind_accepted(_repo, %{state: :bound} = intent), do: {:ok, intent}
  defp bind_accepted(_repo, _intent), do: {:error, :conflict}

  defp reject(id, reason), do: transition(id, &reject_pending(&1, &2, reason))

  defp reject_pending(repo, %{state: :pending} = intent, reason) do
    with :ok <- ChatImages.release(repo, intent.id) do
      repo.update(Ecto.Changeset.change(intent, state: :rejected, error: reason))
    end
  end

  defp reject_pending(_repo, intent, _reason), do: {:ok, intent}

  defp transition(id, fun) do
    durable(fn ->
      Repo.transact(fn repo ->
        intent = repo.one!(from s in ImageSubmission, where: s.id == ^id, lock: "FOR UPDATE")
        fun.(repo, intent)
      end)
    end)
  end

  defp durable(fun) do
    fun.()
  rescue
    error in [DBConnection.ConnectionError, Ecto.ConstraintError, Postgrex.Error] ->
      Logger.warning("Chat image submission transaction failed (#{inspect(error.__struct__)})")
      {:error, :image_submission_unavailable}
  end

  defp send_result(%ImageSubmission{state: :pending} = intent),
    do: {:pending, status_payload(intent)}

  defp send_result(%ImageSubmission{state: :rejected, error: error}) do
    {:error, error}
  end

  defp send_result(intent), do: {:ok, status_payload(intent)}

  defp status_payload(%ImageSubmission{state: :pending, id: id}) do
    %{
      "submission_id" => id,
      "status" => "pending_confirmation",
      "attachment_status" => "processing"
    }
  end

  defp status_payload(%ImageSubmission{state: :rejected, id: id, error: error}),
    do: %{"submission_id" => id, "status" => "rejected", "error" => "chat_#{error}"}

  defp status_payload(%ImageSubmission{state: state, id: id, receipt: receipt}) do
    Map.merge(receipt, %{
      "submission_id" => id,
      "status" => "saved",
      "attachment_status" => if(state == :bound, do: "ready", else: "processing")
    })
  end

  defp valid_receipt?(%{"message_id" => message, "task_id" => task}),
    do: match?({:ok, _}, uuid(message)) and match?({:ok, _}, uuid(task))

  defp valid_receipt?(_), do: false

  defp uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_request}
    end
  end

  defp uuid(_), do: {:error, :invalid_request}
end
