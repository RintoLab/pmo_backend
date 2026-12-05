defmodule RintoPMO.EventBus.FactCardAction do
  @moduledoc false

  @lifetime_seconds 86_400
  @actions %{
    "confirm" => :fact_confirm,
    "reject" => :fact_reject,
    "explorations" => :fact_request_exploration
  }

  # Only v2 submission events are actionable. Other events or old snapshots
  # without v2 pointers can still render the read-only revision link.
  def candidate(%{type: type, payload: payload}) do
    case payload do
      %{
        "resource_id" => id,
        "change" => change,
        "revision_id" => revision,
        "pending_revision_id" => revision,
        "current_revision_id" => base,
        "confirmation" => %{
          "revision_id" => revision,
          "expected_current_revision_id" => base
        }
      }
      when is_binary(id) and is_binary(revision) and
             ((type == "fact.created" and change == "created") or
                (type == "fact.updated" and change == "corrected")) ->
        {:ok, %{"id" => id, "revision_id" => revision, "expected_current_revision_id" => base}}

      _ ->
        :none
    end
  end

  def issue(secret, delivery, action, target, now) do
    timestamp = Integer.to_string(now)
    path = "/api/v1/facts/#{target["id"]}/#{action}"
    proof = mac(secret, delivery, path, action, target, timestamp)
    timestamp <> "." <> Base.encode16(proof, case: :lower)
  end

  def authorize(secret, delivery, path, target, token, now) do
    with ["", "api", "v1", "facts", id, action] <- String.split(path, "/"),
         true <- id == target["id"],
         {:ok, operation} <- Map.fetch(@actions, action),
         {:ok, timestamp, proof} <- decode_token(token),
         true <-
           :crypto.hash_equals(mac(secret, delivery, path, action, target, timestamp), proof) do
      issued = String.to_integer(timestamp)

      cond do
        issued > now -> {:error, :unauthorized}
        now - issued >= @lifetime_seconds -> {:error, :fact_card_expired}
        true -> {:ok, operation, params(action, delivery, target)}
      end
    else
      _invalid -> {:error, :unauthorized}
    end
  end

  defp params("confirm", _delivery, target), do: target
  defp params("reject", _delivery, target), do: Map.delete(target, "expected_current_revision_id")

  defp params("explorations", delivery, target) do
    target
    |> Map.delete("expected_current_revision_id")
    |> Map.put("request_id", "feishu-card:" <> delivery)
  end

  defp decode_token(token) when byte_size(token) in 66..77 do
    with [timestamp, hex] when byte_size(hex) == 64 <- :binary.split(token, "."),
         true <- Regex.match?(~r/\A[0-9]{1,12}\z/, timestamp),
         {:ok, proof} <- Base.decode16(hex, case: :lower) do
      {:ok, timestamp, proof}
    end
  end

  defp decode_token(_token), do: :error

  defp mac(secret, delivery, path, action, target, timestamp) do
    key = :crypto.mac(:hmac, :sha256, secret, "pmo:feishu:fact-card-token:v1")

    scope = [
      delivery,
      "POST",
      path,
      action,
      target["id"],
      target["revision_id"],
      target["expected_current_revision_id"],
      timestamp
    ]

    :crypto.mac(:hmac, :sha256, key, Jason.encode!(scope))
  end
end
