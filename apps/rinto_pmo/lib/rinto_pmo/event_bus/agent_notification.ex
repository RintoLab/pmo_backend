defmodule RintoPMO.EventBus.AgentNotification do
  @moduledoc "Checks declared Feishu 2.0 cards for structure and unsupported interactions, without rewriting them."

  @interactive ~w(form interactive_container input textarea select select_static select_person
                  select_img multi_select multi_select_static multi_select_person checker picker
                  picker_time picker_datetime date_picker overflow)
  @overrides ~w(pc_url android_url ios_url)

  @spec validate(term()) :: :ok | {:error, atom()}
  def validate(%{"card" => card} = payload) when map_size(payload) == 1 do
    with :ok <- structure(card),
         :ok <- card_link(card) do
      walk(card)
    end
  end

  def validate(%{"card" => _}), do: {:error, :unexpected_field}
  def validate(_), do: {:error, :missing}

  defp structure(card) when not is_map(card), do: {:error, :not_object}

  defp structure(%{"schema" => "2.0"} = card) do
    cond do
      not valid_header?(card) -> {:error, :invalid_header}
      not valid_body?(card) -> {:error, :invalid_body}
      Map.has_key?(card, "header") or match?(%{"body" => %{"elements" => [_ | _]}}, card) -> :ok
      true -> {:error, :empty_card}
    end
  end

  defp structure(_), do: {:error, :invalid_schema}

  defp valid_header?(%{"header" => %{"title" => %{"tag" => tag, "content" => content}}}),
    do: tag in ["plain_text", "lark_md"] and is_binary(content)

  defp valid_header?(card), do: not Map.has_key?(card, "header")

  defp valid_body?(%{"body" => %{"elements" => elements}}), do: is_list(elements)
  defp valid_body?(card), do: not Map.has_key?(card, "body")

  defp walk(map) when is_map(map) do
    with :ok <- component(map), do: walk(Map.values(map))
  end

  defp walk([head | tail]) do
    with :ok <- walk(head), do: walk(tail)
  end

  defp walk(_), do: :ok

  defp component(%{"tag" => tag}) when tag in @interactive, do: {:error, :callback_not_supported}
  defp component(%{"tag" => "action"}), do: {:error, :legacy_structure}
  defp component(%{"tag" => _, "name" => _}), do: {:error, :callback_not_supported}
  defp component(%{"form_action_type" => _}), do: {:error, :callback_not_supported}

  defp component(%{"tag" => "button"} = button) do
    cond do
      is_map_key(button, "value") or is_map_key(button, "confirm") ->
        {:error, :callback_not_supported}

      is_map_key(button, "url") or is_map_key(button, "multi_url") ->
        {:error, :legacy_structure}

      not is_list(button["behaviors"]) or button["behaviors"] == [] ->
        {:error, :button_without_url}

      not open_only?(button["behaviors"]) ->
        {:error, :callback_not_supported}

      true ->
        button_urls(button["behaviors"])
    end
  end

  defp component(%{"behaviors" => items}) do
    if open_only?(items), do: :ok, else: {:error, :callback_not_supported}
  end

  defp component(_), do: :ok

  defp open_only?(items),
    do: is_list(items) and Enum.all?(items, &match?(%{"type" => "open_url"}, &1))

  # URL-like names in arbitrary display data (e.g. table columns) are not links.
  defp button_urls(items) do
    cond do
      not Enum.all?(items, &http?(&1["default_url"])) -> {:error, :button_without_url}
      not Enum.all?(items, &valid_overrides?/1) -> {:error, :url_scheme_unsupported}
      true -> :ok
    end
  end

  defp card_link(%{"card_link" => link}) do
    if is_map(link) and http?(link["url"]) and valid_overrides?(link),
      do: :ok,
      else: {:error, :url_scheme_unsupported}
  end

  defp card_link(_), do: :ok

  defp valid_overrides?(link) do
    Enum.all?(@overrides, fn key ->
      value = Map.get(link, key, "")
      value == "" or http?(value)
    end)
  end

  defp http?(value), do: is_binary(value) and Regex.match?(~r{\Ahttps?://}i, value)
end
