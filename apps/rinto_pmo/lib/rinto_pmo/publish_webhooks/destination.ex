defmodule RintoPMO.PublishWebhooks.Destination do
  @moduledoc """
  Protects webhook URLs at rest and checks the address used for each connection.
  """

  import Bitwise

  @label "rinto-pmo:publish-webhook-url:v1"

  @spec protect(String.t()) :: {:ok, binary(), String.t()} | {:error, atom()}
  def protect(url) do
    with {:ok, uri} <- parse(url),
         {:ok, key} <- key() do
      nonce = :crypto.strong_rand_bytes(12)
      {cipher, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, url, @label, true)
      {:ok, <<nonce::binary, tag::binary, cipher::binary>>, uri.host}
    end
  end

  @spec open(binary()) :: {:ok, String.t()} | {:error, :destination_unavailable}
  def open(<<nonce::binary-12, tag::binary-16, cipher::binary>>) do
    with {:ok, key} <- key(),
         url when is_binary(url) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, cipher, @label, tag, false) do
      {:ok, url}
    else
      _ -> {:error, :destination_unavailable}
    end
  end

  @spec resolve(String.t()) :: {:ok, URI.t(), :inet.ip_address()} | {:error, atom()}
  def resolve(url) do
    with {:ok, uri} <- parse(url),
         {:ok, addresses} <- addresses(uri.host) do
      case Enum.find(addresses, &allowed?(&1, trusted?(uri.host))) do
        nil -> {:error, :destination_blocked}
        ip -> {:ok, uri, ip}
      end
    end
  end

  defp key do
    case Application.get_env(:rinto_pmo, :publish_webhook_secret) do
      secret when is_binary(secret) and byte_size(secret) >= 32 ->
        {:ok, :crypto.mac(:hmac, :sha256, secret, @label)}

      _ ->
        {:error, :key_unavailable}
    end
  end

  defp parse(url) when is_binary(url) and byte_size(url) <= 4096 do
    with {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil, port: port} = uri}
         when scheme in ["http", "https"] and is_binary(host) and port in 1..65_535 <-
           URI.new(url),
         :ok <- validate_host(host) do
      {:ok, %{uri | host: String.downcase(host)}}
    else
      _ -> {:error, :destination_blocked}
    end
  end

  defp parse(_url), do: {:error, :destination_blocked}

  defp validate_host(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, ip} ->
        if allowed?(ip, trusted?(host)), do: :ok, else: :error

      {:error, _reason} ->
        if byte_size(host) <= 253 and
             Regex.match?(
               ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\z/i,
               host
             ) do
          :ok
        else
          :error
        end
    end
  end

  defp addresses(host) do
    chars = String.to_charlist(host)

    case :inet.parse_strict_address(chars) do
      {:ok, ip} ->
        {:ok, [ip]}

      {:error, _reason} ->
        resolved =
          for family <- [:inet, :inet6],
              {:ok, addresses} <- [:inet.getaddrs(chars, family)],
              ip <- addresses,
              do: ip

        case resolved do
          [] -> {:error, :dns_failed}
          ips -> {:ok, ips}
        end
    end
  end

  defp trusted?(host) do
    String.downcase(host) in Application.get_env(:rinto_pmo, :publish_webhook_trusted_hosts, [])
  end

  defp allowed?({first, second, _, _}, trusted)
       when first in [10, 127] or (first == 172 and second in 16..31) or
              (first == 192 and second == 168),
       do: trusted

  defp allowed?({first, _, _, _}, _trusted) when first == 0 or first >= 224, do: false
  defp allowed?({100, second, _, _}, _trusted) when second in 64..127, do: false
  defp allowed?({169, 254, _, _}, _trusted), do: false
  defp allowed?({192, 0, third, _}, _trusted) when third in [0, 2], do: false
  defp allowed?({192, 88, 99, _}, _trusted), do: false
  defp allowed?({198, second, _, _}, _trusted) when second in [18, 19], do: false
  defp allowed?({198, 51, 100, _}, _trusted), do: false
  defp allowed?({203, 0, 113, _}, _trusted), do: false
  defp allowed?({_, _, _, _}, _trusted), do: true

  defp allowed?({0, 0, 0, 0, 0, 0, 0, 1}, trusted), do: trusted

  defp allowed?({first, _, _, _, _, _, _, _}, trusted) when (first &&& 0xFE00) == 0xFC00,
    do: trusted

  defp allowed?({0x2001, second, _, _, _, _, _, _}, _trusted)
       when second < 0x200 or second == 0xDB8, do: false

  defp allowed?({first, _, _, _, _, _, _, _}, _trusted) when first in [0x2002, 0x3FFF],
    do: false

  defp allowed?({first, _, _, _, _, _, _, _}, _trusted), do: (first &&& 0xE000) == 0x2000
end
