defmodule RintoPMO.MulticaChat.Client do
  @moduledoc """
  Server-side client for the first-party Multica chat REST API (v0.13.0).

  A session ID is assigned by Multica. Creation and first send are separate so
  that a send failure cannot lose the ID of a session already created. Requests
  are never automatically retried. Use the same submission ID for the same
  message, and reconcile ambiguous writes against Multica before resubmitting.
  """

  @sessions "/api/chat/sessions"
  @session_fields ~w(id agent_id title status created_at updated_at)
  @agent_fields ~w(id name description avatar_url archived_at)
  @message_fields ~w(id chat_session_id role content task_id created_at failure_reason message_kind)
  @submission_fields ~w(message_id task_id message_created_at message_task_id queued)

  @type reason ::
          :not_configured
          | :invalid_request
          | :unauthorized
          | :forbidden
          | :session_not_found
          | :archived
          | :rejected
          | :conflict
          | :timeout
          | :unavailable
          | :unexpected_response
  @type result(value) :: {:ok, value} | {:error, reason()}

  @spec agents() :: result([map()])
  def agents do
    project_list(request(:get, "/api/agents", 200, params: [include_archived: true]), &agent/1)
  end

  @spec sessions() :: result([map()])
  def sessions do
    project_list(request(:get, @sessions, 200, params: [status: "all"]), &session/1)
  end

  @spec create_session(String.t()) :: result(map())
  def create_session(agent_id) do
    with {:ok, id} <- uuid(agent_id),
         {:ok, body} <- request(:post, @sessions, 201, json: %{agent_id: id}) do
      case session(body) do
        %{"agent_id" => ^id} = created -> {:ok, created}
        _other -> {:error, :unexpected_response}
      end
    end
  end

  @spec get_session(String.t()) :: result(map())
  def get_session(session_id) do
    with {:ok, id} <- uuid(session_id),
         {:ok, body} <- request(:get, "#{@sessions}/#{id}", 200, [], :session) do
      case session(body) do
        %{"id" => ^id} = found -> {:ok, found}
        _other -> {:error, :unexpected_response}
      end
    end
  end

  @spec messages(String.t(), nil | %{String.t() => String.t()}) :: result(map())
  def messages(session_id, cursor \\ nil) do
    with {:ok, id} <- uuid(session_id),
         {:ok, params} <- cursor_params(cursor),
         {:ok, body} <-
           request(:get, "#{@sessions}/#{id}/messages/page", 200, [params: params], :session) do
      message_page(body, id)
    end
  end

  @spec send_message(String.t(), String.t(), String.t()) :: result(map())
  def send_message(session_id, content, submission_id)
      when is_binary(content) and content != "" do
    with {:ok, id} <- uuid(session_id),
         {:ok, submission} <- uuid(submission_id),
         {:ok, body} <-
           request(
             :post,
             "#{@sessions}/#{id}/messages",
             201,
             [json: %{content: content, submission_id: submission}],
             :session
           ) do
      case body do
        %{"message_id" => msg, "task_id" => task} when is_binary(msg) and is_binary(task) ->
          {:ok, Map.take(body, @submission_fields)}

        _other ->
          {:error, :unexpected_response}
      end
    end
  end

  def send_message(_session_id, _content, _submission_id), do: {:error, :invalid_request}

  @doc "Queries an explicitly enabled, read-only submission receipt capability."
  @spec submission_receipt(String.t(), String.t(), String.t()) :: result(map() | nil)
  def submission_receipt(session_id, submission_id, content_sha256) do
    settings = Application.get_env(:rinto_pmo, __MODULE__, [])

    if settings[:submission_receipts] do
      with {:ok, session} <- uuid(session_id),
           {:ok, submission} <- uuid(submission_id) do
        request(:get, "#{@sessions}/#{session}/submissions/#{submission}", 200, [], :receipt)
        |> receipt(submission, content_sha256)
      end
    else
      {:error, :not_configured}
    end
  end

  defp receipt(
         {:ok,
          %{
            "submission_id" => id,
            "content_sha256" => hash,
            "message_id" => msg,
            "task_id" => task
          } = body},
         id,
         hash
       ) do
    with {:ok, _} <- uuid(msg), {:ok, _} <- uuid(task) do
      {:ok, Map.take(body, @submission_fields)}
    else
      _ -> {:error, :unexpected_response}
    end
  end

  defp receipt({:ok, nil}, _id, _hash), do: {:ok, nil}
  defp receipt({:ok, _body}, _id, _hash), do: {:error, :unexpected_response}
  defp receipt(error, _id, _hash), do: error

  @spec pending_task(String.t()) :: result(map() | nil)
  def pending_task(session_id) do
    with {:ok, id} <- uuid(session_id),
         {:ok, body} <- request(:get, "#{@sessions}/#{id}/pending-task", 200, [], :session) do
      case body do
        %{"task_id" => task, "status" => status} when is_binary(task) and is_binary(status) ->
          {:ok, Map.take(body, ~w(task_id status created_at))}

        %{} = empty when not is_map_key(empty, "task_id") ->
          {:ok, nil}

        _other ->
          {:error, :unexpected_response}
      end
    end
  end

  @doc "Reads text transcript rows for an already associated chat task; not a public task lookup."
  @spec transcript(String.t(), non_neg_integer() | nil) :: result([map()])
  def transcript(task_id, since)
      when is_nil(since) or (is_integer(since) and since in 0..2_147_483_647) do
    params = if is_nil(since), do: [], else: [since: since]
    after_seq = since || -1

    with {:ok, id} <- uuid(task_id),
         {:ok, rows} when is_list(rows) <-
           request(:get, "/api/tasks/#{id}/messages", 200, params: params) do
      text_rows =
        for %{"task_id" => ^id, "type" => "text", "seq" => seq, "content" => text} <- rows,
            is_integer(seq) and seq > after_seq and is_binary(text),
            do: %{"seq" => seq, "content" => text}

      {:ok, text_rows}
    else
      {:ok, _other} -> {:error, :unexpected_response}
      error -> error
    end
  end

  def transcript(_task_id, _since), do: {:error, :invalid_request}

  defp request(method, path, expected, options, scope \\ :workspace) do
    settings = Application.get_env(:rinto_pmo, __MODULE__, [])

    with {:ok, origin, token, workspace} <- credentials(settings) do
      settings
      |> Keyword.get(:req_options, [])
      |> Keyword.merge(options)
      |> Keyword.merge(
        method: method,
        url: URI.to_string(%{origin | path: path}),
        headers: [{"authorization", "Bearer #{token}"}, {"x-workspace-id", workspace}],
        retry: false,
        redirect: false,
        receive_timeout: 10_000
      )
      |> Req.request()
      |> response(expected, scope)
    end
  end

  @doc false
  def credentials do
    credentials(Application.get_env(:rinto_pmo, __MODULE__, []))
  end

  defp credentials(settings) do
    with origin when is_binary(origin) <- settings[:origin],
         {:ok,
          %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil, path: path} =
            uri}
         when is_binary(host) and host != "" and path in [nil, "", "/"] <- URI.new(origin),
         {:ok, workspace} <- uuid(settings[:workspace_id]),
         <<"mul_", secret::binary>> = token when byte_size(secret) > 0 <- settings[:token] do
      {:ok, uri, token, workspace}
    else
      _invalid -> {:error, :not_configured}
    end
  end

  defp response({:ok, %Req.Response{status: expected, body: body}}, expected, _scope),
    do: {:ok, body}

  defp response(
         {:ok, %Req.Response{status: 404, body: %{"error" => "chat session not found"}}},
         _expected,
         :session
       ),
       do: {:error, :session_not_found}

  defp response(
         {:ok, %Req.Response{status: status, body: %{"error" => "chat session is archived"}}},
         _expected,
         :session
       )
       when status in [400, 409],
       do: {:error, :archived}

  defp response({:ok, %Req.Response{status: 404}}, _expected, :receipt), do: {:ok, nil}

  defp response({:ok, %Req.Response{status: 401}}, _expected, _scope), do: {:error, :unauthorized}
  defp response({:ok, %Req.Response{status: 403}}, _expected, _scope), do: {:error, :forbidden}
  defp response({:ok, %Req.Response{status: 400}}, _expected, _scope), do: {:error, :rejected}
  defp response({:ok, %Req.Response{status: 409}}, _expected, _scope), do: {:error, :conflict}

  defp response({:ok, %Req.Response{status: status}}, _expected, _scope)
       when status >= 500 or status == 429,
       do: {:error, :unavailable}

  defp response({:ok, %Req.Response{}}, _expected, _scope), do: {:error, :unexpected_response}

  defp response({:error, %Req.TransportError{reason: :timeout}}, _expected, _scope),
    do: {:error, :timeout}

  defp response({:error, %Req.TransportError{}}, _expected, _scope), do: {:error, :unavailable}
  defp response({:error, _other}, _expected, _scope), do: {:error, :unexpected_response}

  defp project_list({:ok, rows}, project) when is_list(rows) do
    projected = Enum.map(rows, project)
    if Enum.any?(projected, &is_nil/1), do: {:error, :unexpected_response}, else: {:ok, projected}
  end

  defp project_list({:ok, _other}, _project), do: {:error, :unexpected_response}
  defp project_list(error, _project), do: error

  defp agent(%{"id" => id, "name" => name} = agent) when is_binary(id) and is_binary(name),
    do: Map.take(agent, @agent_fields)

  defp agent(_invalid), do: nil

  defp session(%{"id" => id, "agent_id" => agent_id, "status" => status} = session)
       when is_binary(id) and is_binary(agent_id) and status in ["active", "archived"],
       do: Map.take(session, @session_fields)

  defp session(_invalid), do: nil

  defp message_page(%{"messages" => messages, "has_more" => has_more} = body, id)
       when is_boolean(has_more) do
    cursor = Map.get(body, "next_cursor")

    with {:ok, rows} <- project_list({:ok, messages}, &message(&1, id)),
         {:ok, _params} <- cursor_params(cursor),
         true <- has_more == not is_nil(cursor) do
      cursor = if cursor, do: Map.take(cursor, ~w(created_at id))
      {:ok, %{"messages" => rows, "has_more" => has_more, "next_cursor" => cursor}}
    else
      _invalid -> {:error, :unexpected_response}
    end
  end

  defp message_page(_other, _id), do: {:error, :unexpected_response}

  defp message(
         %{"id" => id, "chat_session_id" => session, "role" => role, "content" => content} = row,
         session
       )
       when is_binary(id) and is_binary(role) and is_binary(content),
       do: Map.take(row, @message_fields)

  defp message(_invalid, _session), do: nil

  defp cursor_params(nil), do: {:ok, []}

  defp cursor_params(%{"created_at" => timestamp, "id" => id}) when is_binary(timestamp) do
    with {:ok, _date, _offset} <- DateTime.from_iso8601(timestamp),
         {:ok, id} <- uuid(id) do
      # Do not reformat the timestamp: the upstream cursor can have nanosecond precision.
      {:ok, [before_created_at: timestamp, before_id: id]}
    else
      _invalid -> {:error, :invalid_request}
    end
  end

  defp cursor_params(_invalid), do: {:error, :invalid_request}

  defp uuid(id) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, cast} -> {:ok, cast}
      :error -> {:error, :invalid_request}
    end
  end

  defp uuid(_invalid), do: {:error, :invalid_request}
end
