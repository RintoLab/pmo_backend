defmodule RintoPMO.Notify.Payload do
  @moduledoc false

  @fields ~w(source event_id category urgency title body link)
  @identifier ~r/\A[a-z0-9._-]{1,64}\z/
  @non_printable ~r/[\p{Cc}\p{Cs}\p{Zl}\p{Zp}]/u

  def normalize(params) when is_map(params) do
    with true <- Enum.all?(Map.keys(params), &(&1 in @fields)),
         %{"source" => source, "event_id" => event, "category" => category} <- params,
         true <- identifier?(source) and identifier?(category) and text?(event, 160),
         true <- text?(params["title"], 60) and text?(params["body"], 160),
         urgency when urgency in ["normal", "urgent"] <- Map.get(params, "urgency", "normal"),
         {:ok, link} <- link(Map.fetch(params, "link")) do
      {:ok, params |> Map.put("urgency", urgency) |> Map.put("link", link)}
    else
      {:error, :invalid_link} = error -> error
      _invalid -> {:error, :invalid_fields}
    end
  end

  def normalize(_params), do: {:error, :invalid_fields}

  def digest(payload),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(payload, [:deterministic]))

  def text?(value, limit) when is_binary(value) and byte_size(value) <= 4 * limit do
    String.valid?(value) and String.trim(value) != "" and String.length(value) <= limit and
      not Regex.match?(@non_printable, value)
  end

  def text?(_value, _limit), do: false

  def origin(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, port: port}}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        if Regex.match?(~r/\A[a-z0-9.-]+\z/i, host), do: {String.downcase(host), port}

      _invalid ->
        nil
    end
  end

  def allowed_link?(%{"link" => nil}, _allowed_origins), do: true

  def allowed_link?(%{"link" => %{"url" => url}}, allowed_origins),
    do: origin(url) in allowed_origins

  defp identifier?(value), do: is_binary(value) and Regex.match?(@identifier, value)

  defp link(:error), do: {:ok, nil}

  defp link({:ok, %{"label" => label, "url" => url} = link})
       when map_size(link) == 2 and is_binary(url) and byte_size(url) <= 2048 do
    with true <- text?(label, 30),
         {host, port} <- origin(url) do
      uri = URI.parse(url)
      {:ok, %{"label" => label, "url" => URI.to_string(%{uri | host: host, port: port})}}
    else
      _invalid -> {:error, :invalid_link}
    end
  end

  defp link(_value), do: {:error, :invalid_link}
end
