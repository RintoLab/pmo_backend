defmodule SandboxPairing do
  @keys ~w(issue pg_volume database minio_volume store bucket region)

  # Independent, non-secret observations supplied by the environment owner.
  # This is a consistency gate, NOT discovery or proof of resource ownership.
  def valid?(evidence, env, phase \\ :routed)

  def valid?(
        %{
          "original" => original,
          "observed" => live,
          "open_window_seconds" => old,
          "lifecycle" => lifecycle
        } = evidence,
        env,
        phase
      )
      when is_map(original) and is_map(live) do
    bucket = original["bucket"]
    upload = seconds(env["RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS"] || "600")
    bind = seconds(env["RINTO_ATTACHMENT_BIND_TTL_SECONDS"] || "86400")

    Enum.all?(@keys, fn k -> present?(original[k]) and live[k] == original[k] end) and
      original["database"] == "rinto_pmo_dev" and original["issue"] == env["ISSUE_UUID"] and
      original["pg_volume"] != original["minio_volume"] and
      original["region"] == env["RINTO_S3_REGION"] and
      bucket == env["RINTO_S3_BUCKET"] and env["DB_HOST"] == "db" and
      env["RINTO_S3_ENDPOINT"] == "http://minio:9000" and
      https?(env["RINTO_S3_DOWNLOAD_ENDPOINT"]) and https?(env["RINTO_FRONTEND_ORIGIN"]) and
      env["RINTO_S3_DOWNLOAD_ENDPOINT"] != env["RINTO_FRONTEND_ORIGIN"] and
      env["RINTO_S3_PROVIDER"] == "custom" and env["RINTO_S3_BUCKET_ADDRESSING"] == "path" and
      env["RINTO_S3_ENDPOINT_MODE"] == "service" and
      upload > 0 and bind >= upload and is_integer(old) and old >= 0 and
      lifetime(lifecycle) > max(old, bind) and
      routes_agree?(phase, evidence, env, original)
  end

  def valid?(_, _, _), do: false

  # A private check does not accept a planned mapping as routing evidence.
  defp routes_agree?(:private, evidence, _, _), do: not Map.has_key?(evidence, "route")

  defp routes_agree?(:routed, %{"route" => route}, env, original) when is_map(route) do
    route["store"] == original["store"] and route["bucket"] == original["bucket"] and
      route["origin"] == env["RINTO_S3_DOWNLOAD_ENDPOINT"] and
      route["web_origin"] == env["RINTO_FRONTEND_ORIGIN"]
  end

  defp routes_agree?(_, _, _, _), do: false

  # Accept the single, fully understood rule; never guess about wider filters.
  defp lifetime(
         %{
           "Rules" => [
             %{
               "Status" => "Enabled",
               "Filter" => filter,
               "Expiration" => %{"Days" => days} = expiry
             } = rule
           ]
         } = policy
       )
       when is_integer(days) and days > 0 and map_size(policy) == 1 do
    if filter == %{"Prefix" => "attachment-uploads/"} and map_size(expiry) == 1 and
         Map.drop(rule, ~w(ID Status Filter Expiration)) == %{}, do: days * 86_400, else: 0
  end

  defp lifetime(_), do: 0

  defp present?(s), do: is_binary(s) and s != "" and String.trim(s) == s
  defp https?(s), do: present?(s) and Regex.match?(~r|^https://[a-z0-9.-]+$|, s)

  defp seconds(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> 0
    end
  end
end
