defmodule RintoPMOWeb.PrototypePreview.Settings do
  @moduledoc false

  @default_bind_ip {127, 0, 0, 1}
  @invalid_bind_ip "RINTO_PROTOTYPE_PREVIEW_BIND_IP must be a valid IP address"

  defstruct [:origin, :host, :frame_origin, :port, :dev_instance, bind_ip: @default_bind_ip]

  @dev_suffix "dev.kenton.wang"
  @dev_instance ~r/\A[a-z0-9](?:[a-z0-9-]{0,53}[a-z0-9])?\z/
  @loopback ["localhost", "127.0.0.1"]
  @dns_name ~r/\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\z/

  def load do
    case Application.get_env(:rinto_pmo_web, __MODULE__) do
      nil -> {:error, :prototype_preview_unavailable}
      config -> {:ok, build!(config)}
    end
  end

  def for_api_host(host) do
    with {:ok, settings} <- load() do
      if allowed_api_host?(settings.host, host, settings.dev_instance),
        do: {:ok, settings},
        else: {:error, :prototype_preview_unavailable}
    end
  end

  def build!(config) do
    preview = origin!(config[:origin], "RINTO_PROTOTYPE_PREVIEW_ORIGIN")
    frame = origin!(config[:frame_origin], "RINTO_PROTOTYPE_FRAME_ORIGIN")
    api_host = Keyword.fetch!(config, :api_host)
    dev_instance = config[:dev_instance]
    validate_sites!(preview, frame, api_host, dev_instance)
    port = config[:port]

    unless is_integer(port) and port in 1..65_535 do
      raise "RINTO_PROTOTYPE_PREVIEW_PORT must be a valid port"
    end

    %__MODULE__{
      origin: URI.to_string(preview),
      host: preview.host,
      frame_origin: URI.to_string(frame),
      bind_ip: parse_bind_ip!(config[:bind_ip]),
      port: port,
      dev_instance: dev_instance
    }
  end

  def bind_ip!(%__MODULE__{dev_instance: nil, bind_ip: ip}), do: ip

  def bind_ip!(%__MODULE__{dev_instance: instance}) do
    case :inet.getaddr(String.to_charlist("preview-#{instance}"), :inet) do
      {:ok, ip} ->
        ip

      {:error, reason} ->
        raise "Cannot resolve the container's preview interface: #{inspect(reason)}"
    end
  end

  defp parse_bind_ip!(nil), do: @default_bind_ip

  defp parse_bind_ip!(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        @default_bind_ip

      address ->
        # OTP accepts some IPv6 zone IDs but the address tuple cannot retain the scope.
        with false <- String.contains?(address, "%"),
             {:ok, ip} <- :inet.parse_strict_address(:binary.bin_to_list(address)) do
          ip
        else
          _ -> raise @invalid_bind_ip
        end
    end
  end

  defp parse_bind_ip!(_), do: raise(@invalid_bind_ip)

  defp validate_sites!(preview, frame, api_host, nil) do
    unless separate_site?(preview.host, frame.host) and separate_site?(preview.host, api_host) do
      raise "The preview origin must not share a cookie domain with either PMO origin"
    end
  end

  defp validate_sites!(preview, frame, api_host, instance) do
    unless Regex.match?(@dev_instance, instance) and
             default_https?(preview, "#{instance}-preview.#{@dev_suffix}") and
             default_https?(frame, dev_frame_host(instance)) and
             allowed_api_host?(preview.host, api_host, instance) do
      raise "Development preview needs the HTTPS frame and preview hosts for this Docker instance"
    end
  end

  defp allowed_api_host?(preview_host, api_host, instance) do
    separate_site?(preview_host, api_host) or
      (not is_nil(instance) and String.downcase(api_host) == dev_frame_host(instance))
  end

  defp default_https?(uri, host),
    do: uri.scheme == "https" and uri.port == 443 and uri.host == host

  defp dev_frame_host(instance), do: "#{instance}.#{@dev_suffix}"

  defp origin!(value, name) do
    with true <- is_binary(value),
         {:ok,
          %URI{
            scheme: scheme,
            host: host,
            port: port,
            userinfo: nil,
            path: path,
            query: nil,
            fragment: nil
          } = uri} <- URI.new(value),
         true <- is_binary(host) and byte_size(host) <= 253 and port in 1..65_535,
         true <- path in [nil, "", "/"],
         host = String.downcase(host),
         true <-
           (scheme == "https" and Regex.match?(@dns_name, host)) or
             (host in @loopback and scheme in ["http", "https"]) do
      %{uri | host: host, path: nil}
    else
      _ -> raise "#{name} must be an HTTPS origin (HTTP is allowed only for loopback)"
    end
  end

  # Conservative cookie boundary, without a runtime public-suffix dependency:
  # hosts with the same last two DNS labels are never considered independent.
  defp separate_site?(left, right), do: site(left) != site(right)

  defp site(host) do
    host |> String.downcase() |> String.trim_trailing(".") |> String.split(".") |> Enum.take(-2)
  end
end
