defmodule RintoPMO.Notify.Feishu do
  @moduledoc false

  alias RintoPMO.Notify

  @registration_path "/oauth/v1/app/registration"
  @verification_hosts ~w(accounts.feishu.cn accounts.larksuite.com open.feishu.cn)
  @verification_path "/page/launcher"
  @token_invalid [99_991_663, 99_991_665, 99_991_668]
  @rate_codes [230_020, 99_991_400]
  @permission_codes [230_002, 230_027, 230_035, 99_991_672]

  def begin_registration(name) do
    options = [
      action: "begin",
      archetype: "PersonalAgent",
      auth_method: "client_secret",
      request_user_info: "open_id tenant_brand"
    ]

    with {:ok, %Req.Response{status: status, body: body}} when status in 200..299 <-
           registration_request("feishu", options),
         %{"device_code" => code, "verification_uri_complete" => url}
         when is_binary(code) and code != "" and is_binary(url) <- body,
         {:ok, url} <- verification_url(url, name) do
      ttl = positive(body["expires_in"], positive(body["expire_in"], 600))
      {:ok, code, url, positive(body["interval"], 5), ttl}
    else
      _failure -> {:error, :registration_unavailable}
    end
  end

  def poll_registration(brand, code) do
    case registration_request(brand, action: "poll", device_code: code) do
      {:ok, %Req.Response{status: status}} when status == 429 -> :slow_down
      {:ok, %Req.Response{status: status}} when status >= 500 -> :pending
      {:ok, %Req.Response{body: body}} when is_map(body) -> poll_result(body, brand)
      {:ok, _invalid} -> {:error, "registration_unavailable"}
      {:error, _transport} -> :pending
    end
  end

  defp poll_result(%{"user_info" => %{"tenant_brand" => "lark"}}, "feishu"), do: :switch_to_lark

  defp poll_result(%{"error" => error}, _brand) when error not in [nil, ""] do
    case error do
      "authorization_pending" ->
        :pending

      "slow_down" ->
        :slow_down

      "access_denied" ->
        {:error, "registration_denied"}

      expired when expired in ["expired_token", "invalid_grant"] ->
        {:error, "registration_expired"}

      _other ->
        {:error, "registration_unavailable"}
    end
  end

  defp poll_result(%{"client_id" => id, "client_secret" => secret} = body, brand)
       when is_binary(id) and id != "" and is_binary(secret) and secret != "" do
    info = if is_map(body["user_info"]), do: body["user_info"], else: %{}

    case info["tenant_brand"] do
      value when value in [nil, "", brand] -> {:registered, id, secret, info}
      _different_brand -> {:error, "registration_unavailable"}
    end
  end

  defp poll_result(_incomplete, _brand), do: :pending

  def tenant_token(bot, secret) do
    request(api_origin(bot.brand), "/open-apis/auth/v3/tenant_access_token/internal",
      json: %{app_id: bot.app_id, app_secret: secret}
    )
    |> token_result()
  end

  defp token_result({:ok, %Req.Response{status: status, body: body} = response})
       when status in 200..299 do
    case body do
      %{"code" => 0, "tenant_access_token" => token, "expire" => ttl}
      when is_binary(token) and token != "" and is_integer(ttl) and ttl > 0 ->
        {:ok, token, ttl}

      _unexpected ->
        token_failure(response)
    end
  end

  defp token_result({:ok, response}), do: token_failure(response)
  defp token_result({:error, _transport}), do: {:retry, "feishu_token_unavailable", 0, false}

  defp token_failure(response) do
    case classify(response) do
      {:retry, code, wait, _ambiguity} -> {:retry, code, wait, false}
      {:failed, code} -> {:failed, code}
      _invalid -> {:failed, "credentials_unavailable"}
    end
  end

  def send_message(bot, delivery, token) do
    send_card(bot, delivery.id, card(delivery.payload), token)
    |> elem(0)
  end

  def send_card(bot, id, card, token) do
    api_origin(bot.brand)
    |> request("/open-apis/im/v1/messages",
      auth: {:bearer, token},
      params: [receive_id_type: "open_id"],
      json: %{
        receive_id: bot.open_id,
        msg_type: "interactive",
        uuid: id,
        content: Jason.encode!(card)
      }
    )
    |> observe_message(nil)
  end

  def update_card(bot, message_id, card, token) do
    # Keep opaque IDs in a single path segment, including literal dot segments.
    segment = URI.encode(message_id, &(URI.char_unreserved?(&1) and &1 != ?.))

    api_origin(bot.brand)
    |> request("/open-apis/im/v1/messages/" <> segment,
      method: :patch,
      auth: {:bearer, token},
      json: %{content: Jason.encode!(card)}
    )
    |> observe_message(message_id)
  end

  defp observe_message({:ok, %Req.Response{status: status, body: %{"code" => 0}}}, id)
       when status in 200..299 and is_binary(id),
       do: {{:sent, id}, %{"http_status" => status}}

  defp observe_message({:ok, response}, id),
    do: {classify_message(response, id), %{"http_status" => response.status}}

  defp observe_message({:error, _transport}, _id),
    do: {{:retry, "feishu_transport", 0, true}, %{}}

  defp classify_message(%Req.Response{status: 408} = response, id) when is_binary(id),
    do: {:retry, "feishu_unavailable", retry_after(response), true}

  defp classify_message(%Req.Response{status: 400, body: %{"code" => 230_011}}, id)
       when is_binary(id),
       do: {:failed, "feishu_message_recalled"}

  defp classify_message(%Req.Response{status: 400, body: %{"code" => 230_031}}, id)
       when is_binary(id),
       do: {:failed, "feishu_message_expired"}

  defp classify_message(%Req.Response{status: 400, body: %{"code" => 230_110}}, id)
       when is_binary(id),
       do: {:failed, "feishu_message_deleted"}

  defp classify_message(response, _id), do: classify(response)

  defp classify(%Req.Response{status: status} = response) when status >= 500,
    do: {:retry, "feishu_unavailable", retry_after(response), true}

  defp classify(%Req.Response{status: 429} = response),
    do: {:retry, "feishu_rate_limited", retry_after(response), false}

  defp classify(%Req.Response{
         status: status,
         body: %{"code" => 0, "data" => %{"message_id" => id}}
       })
       when status in 200..299 and is_binary(id) and id != "",
       do: {:sent, id}

  defp classify(%Req.Response{body: %{"code" => code}} = response) when code in @rate_codes,
    do: {:retry, "feishu_rate_limited", retry_after(response), false}

  defp classify(%Req.Response{body: %{"code" => code}}) when code in @token_invalid,
    do: :token_invalid

  defp classify(%Req.Response{body: %{"code" => code}} = response) when code in [230_049, 60_012],
    do: {:retry, "feishu_duplicate_unconfirmed", retry_after(response), true}

  defp classify(%Req.Response{body: %{"code" => code}}) when code in [230_006, 99_991_662],
    do: {:failed, "feishu_app_unavailable"}

  defp classify(%Req.Response{body: %{"code" => 230_013}}),
    do: {:failed, "feishu_recipient_unavailable"}

  defp classify(%Req.Response{body: %{"code" => code}}) when code in @permission_codes,
    do: {:failed, "feishu_permission_denied"}

  defp classify(%Req.Response{status: 403}), do: {:failed, "feishu_permission_denied"}

  defp classify(%Req.Response{body: %{"code" => code}}) when is_integer(code) and code != 0,
    do: {:failed, "feishu_rejected"}

  defp classify(%Req.Response{status: status}) when status in 400..499,
    do: {:failed, "feishu_rejected"}

  defp classify(_unexpected), do: {:retry, "feishu_unconfirmed", 0, true}

  defp retry_after(response) do
    case Req.Response.get_header(response, "retry-after") do
      [value | _more] -> parse_retry_after(value)
      [] -> 0
    end
  end

  defp parse_retry_after(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> seconds
      _not_seconds -> retry_after_date(value)
    end
  end

  defp retry_after_date(value) do
    with {{_, _, _}, {_, _, _}} = date <-
           :httpd_util.convert_request_date(String.to_charlist(value)),
         {:ok, expiry} <- NaiveDateTime.from_erl(date) do
      max(0, NaiveDateTime.diff(expiry, DateTime.to_naive(Notify.now())))
    else
      _invalid -> 0
    end
  end

  defp card(payload) do
    %{
      header: %{
        title: plain_text(payload["title"]),
        template: if(payload["urgency"] == "urgent", do: "red", else: "blue")
      },
      elements: [%{tag: "div", text: plain_text(payload["body"])}] ++ button(payload["link"])
    }
  end

  defp plain_text(value), do: %{tag: "plain_text", content: value}
  defp button(nil), do: []

  defp button(%{"label" => label, "url" => url}) do
    [%{tag: "action", actions: [%{tag: "button", text: plain_text(label), url: url}]}]
  end

  defp verification_url(url, name) do
    with {:ok,
          %URI{
            scheme: "https",
            host: host,
            port: 443,
            path: @verification_path,
            userinfo: nil,
            fragment: nil
          } = uri}
         when host in @verification_hosts <- URI.new(url),
         %{"user_code" => code} when code != "" <- URI.decode_query(uri.query || "") do
      additions =
        %{preset: false, scopes: %{tenant: ["im:message:send_as_bot"]}}
        |> Jason.encode!()
        |> :zlib.gzip()
        |> Base.url_encode64(padding: false)

      query = %{
        "user_code" => code,
        "from" => "sdk",
        "tp" => "sdk",
        "source" => "go-sdk/rinto-pmo",
        "createOnly" => "true",
        "name" => name,
        "addons" => additions
      }

      {:ok, URI.to_string(%{uri | query: URI.encode_query(query)})}
    else
      _invalid -> {:error, :invalid_verification_url}
    end
  end

  defp registration_request(brand, form),
    do: request(accounts_origin(brand), @registration_path, form: form)

  defp request(origin, path, options) do
    [
      method: :post,
      url: origin <> path,
      retry: false,
      redirect: false,
      receive_timeout: 4_000,
      connect_options: [timeout: 3_000]
    ]
    |> Keyword.merge(Notify.config(:req_options, []))
    |> Keyword.merge(options)
    |> Req.request()
  end

  defp positive(value, _default) when is_integer(value) and value > 0, do: value
  defp positive(_value, default), do: default

  defp accounts_origin("feishu"),
    do: Notify.config(:accounts_origin, "https://accounts.feishu.cn")

  defp accounts_origin("lark"),
    do: Notify.config(:lark_accounts_origin, "https://accounts.larksuite.com")

  defp api_origin("feishu"), do: Notify.config(:api_origin, "https://open.feishu.cn")
  defp api_origin("lark"), do: Notify.config(:lark_api_origin, "https://open.larksuite.com")
end
