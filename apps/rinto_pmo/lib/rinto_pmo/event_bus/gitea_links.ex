defmodule RintoPMO.EventBus.GiteaLinks do
  @moduledoc false
  alias RintoPMO.EventBus.Gitea

  def configured_base(inbound_id) do
    config = Application.get_env(:rinto_pmo, :gitea_browser_bases, %{})
    base(Map.get(config, inbound_id))
  end

  defp base(value) do
    with {:ok, uri} <- https_uri(value),
         path = uri.path || "",
         true <- canonical_prefix?(path) do
      URI.to_string(%{uri | authority: nil, path: if(path == "/", do: "", else: path)})
    else
      _invalid -> nil
    end
  end

  # New internal notifications keep the browser destinations supplied by Gitea.
  def normalize(:native, _payload, _sha, candidates) do
    pr =
      case candidates.pr do
        {_number, url} -> url
        nil -> nil
      end

    for {key, url} <- [{"repository", candidates.repository}, {"run", candidates.run}, {"pr", pr}],
        is_binary(url) and url != "",
        into: %{},
        do: {key, url}
  end

  # Preserve normalization for replaying historical v2 receipts.
  def normalize(base, payload, sha, candidates) do
    with base when is_binary(base) <- base,
         {:ok, parts} <- Gitea.repository_parts(payload["repository"]),
         true <- Enum.all?(parts, &safe_segment?/1) do
      root = base <> "/" <> Enum.map_join(parts, "/", &encode/1)
      repo = prove(candidates.repository, root)
      run = prove(candidates.run, root <> "/actions/runs/#{payload["run_id"]}")

      pr =
        case candidates.pr do
          {number, url} -> prove(url, root <> "/pulls/#{number}")
          nil -> nil
        end

      %{}
      |> put("repository", repo)
      |> put("run", run)
      |> put("pr", pr)
      |> put("commit", if(repo && sha, do: root <> "/commit/" <> sha))
    else
      _invalid -> %{}
    end
  end

  # Do not reconstruct a lost link from identifiers at send time. The original
  # native evidence was only valid under the admission snapshot.
  def recheck(context, _inbound_id, :native), do: context

  def recheck(context, inbound_id, snapshot) do
    if snapshot && snapshot == configured_base(inbound_id),
      do: context,
      else: Map.delete(context, "links")
  end

  defp put(links, _key, nil), do: links
  defp put(links, key, value), do: Map.put(links, key, value)

  defp prove(candidate, expected) do
    with {:ok, uri} <- https_uri(candidate),
         {:ok, target} <- https_uri(expected),
         true <- {uri.host, uri.port, uri.path} == {target.host, target.port, target.path} do
      expected
    else
      _invalid -> nil
    end
  end

  defp https_uri(value) when is_binary(value) do
    with true <- String.valid?(value),
         [authority] <- Regex.run(~r/\Ahttps:\/\/([^\/?#]+)/i, value, capture: :all_but_first),
         {:ok,
          %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil} =
            uri}
         when is_binary(host) and port in 1..65_535 <- URI.new(value),
         true <- valid_authority?(authority) and valid_host?(host) do
      {:ok, %{uri | host: String.downcase(host)}}
    else
      _invalid -> :error
    end
  end

  defp https_uri(_), do: :error

  defp valid_authority?(authority),
    do: Regex.match?(~r/\A(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]+)?\z/, authority)

  defp valid_host?(host) do
    if String.contains?(host, ":") do
      match?({:ok, _}, :inet.parse_ipv6_address(String.to_charlist(host)))
    else
      byte_size(host) <= 253 and
        Enum.all?(
          String.split(host, "."),
          &Regex.match?(~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/i, &1)
        )
    end
  end

  defp canonical_prefix?(path) when path in ["", "/"], do: true

  defp canonical_prefix?("/" <> path) do
    path
    |> String.split("/")
    |> Enum.all?(fn segment ->
      decoded = URI.decode(segment)
      safe_segment?(decoded) and encode(decoded) == segment
    end)
  end

  defp canonical_prefix?(_), do: false

  defp safe_segment?(segment),
    do:
      segment not in ["", ".", ".."] and String.valid?(segment) and
        not Regex.match?(~r/[\p{Cc}\/\\%]/u, segment)

  defp encode(segment), do: URI.encode(segment, &URI.char_unreserved?/1)
end
