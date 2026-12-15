defmodule RintoPMO.EventBus.AgentNotificationTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.EventBus
  alias RintoPMO.EventBus.AgentNotification

  @title %{"title" => %{"tag" => "plain_text", "content" => "Cleanup"}}
  @link %{"type" => "open_url", "default_url" => "https://multica.example/item"}
  @button %{"tag" => "button", "behaviors" => [@link]}

  defp card(element), do: %{"schema" => "2.0", "body" => %{"elements" => [element]}}
  defp validate(card), do: AgentNotification.validate(%{"card" => card})

  test "requires exactly a card; validates both optional sections even if one suffices" do
    assert {:error, :missing} = AgentNotification.validate(%{})
    assert {:error, :unexpected_field} = AgentNotification.validate(%{"card" => %{}, "bot" => 1})
    assert :ok = validate(%{"schema" => "2.0", "header" => @title})
    assert :ok = validate(card(%{"tag" => "person", "id" => "test"}))

    for bad <- [nil, 1, [], "{}"], do: assert({:error, :not_object} = validate(bad))

    for bad <- [%{}, %{"schema" => 2.0}, %{"schema" => "1.0"}] do
      assert {:error, :invalid_schema} = validate(bad)
    end

    for bad <- [
          nil,
          [],
          %{},
          %{"title" => "text"},
          put_in(@title, ["title", "tag"], "div"),
          put_in(@title, ["title", "content"], nil)
        ] do
      assert {:error, :invalid_header} = validate(Map.put(card(@button), "header", bad))
    end

    for bad <- [nil, [], %{}, %{"elements" => %{}}] do
      assert {:error, :invalid_body} =
               validate(%{"schema" => "2.0", "header" => @title, "body" => bad})
    end

    assert {:error, :empty_card} = validate(%{"schema" => "2.0"})
    assert {:error, :empty_card} = validate(%{"schema" => "2.0", "body" => %{"elements" => []}})
  end

  test "rejects invalid keys and text before persisting or hashing" do
    {:ok, address} = EventBus.InboundWebhooks.create(%{"name" => "Validation"})

    for element <- [
          %{tag: "hr"},
          %{"k\0" => 1},
          %{"tag" => "markdown", "content" => <<255>>},
          "\0"
        ] do
      assert {:error, {:invalid_fields, %{card: :invalid_json}}} =
               EventBus.submit_inbound(address.id, [], %{
                 "source" => "multica",
                 "event_id" => "invalid",
                 "type" => "agent.notification",
                 "payload" => %{"card" => card(element)}
               })
    end
  end

  test "checks interactions recursively, including implicit callbacks and mixed behaviors" do
    tags =
      ~w(form interactive_container input textarea select select_static select_person select_img
              multi_select multi_select_static multi_select_person checker picker picker_time
              picker_datetime date_picker overflow)

    for tag <- tags do
      assert {:error, :callback_not_supported} =
               validate(card(%{"tag" => tag, "behaviors" => [@link]}))
    end

    for component <- [
          %{"tag" => "checker"},
          %{"tag" => "div", "name" => nil},
          %{"form_action_type" => "submit"},
          %{"behaviors" => [%{"type" => "callback"}]},
          %{"behaviors" => 42},
          Map.put(@button, "value", nil),
          Map.put(@button, "confirm", false),
          %{@button | "behaviors" => [@link, %{"type" => "callback"}]},
          %{@button | "behaviors" => [nil]}
        ] do
      nested = %{
        "tag" => "column_set",
        "columns" => [%{"tag" => "column", "elements" => [@button, component]}]
      }

      assert {:error, :callback_not_supported} = validate(card(nested))
    end
  end

  test "does not accept old actions, old buttons or missing and malformed URL behaviors" do
    for legacy <- [
          %{"tag" => "action"},
          %{"tag" => "button", "url" => "https://example.org"},
          Map.put(@button, "multi_url", %{})
        ] do
      assert {:error, :legacy_structure} = validate(card(legacy))
    end

    assert {:error, :button_without_url} = validate(card(%{"tag" => "button"}))

    for items <- [
          [],
          nil,
          @link,
          [%{"type" => "open_url"}],
          [@link, %{@link | "default_url" => ""}],
          [%{@link | "default_url" => "lark://unsupported"}]
        ] do
      assert {:error, :button_without_url} = validate(card(%{@button | "behaviors" => items}))
    end
  end

  test "only structured button and card links restrict schemes, including each platform override" do
    link = %{"url" => "HTTP://example.org"}
    assert :ok = validate(Map.put(card(@button), "card_link", link))

    for bad <- [nil, [], %{}, %{"url" => ""}, %{"url" => "lark://unsupported"}] do
      assert {:error, :url_scheme_unsupported} =
               validate(Map.put(card(@button), "card_link", bad))
    end

    for key <- ~w(pc_url android_url ios_url),
        value <- ["", "HtTpS://example.org", nil, 2, "lark://unsupported"] do
      expected =
        if value in ["", "HtTpS://example.org"], do: :ok, else: {:error, :url_scheme_unsupported}

      assert validate(card(%{@button | "behaviors" => [Map.put(@link, key, value)]})) == expected
      assert validate(Map.put(card(@button), "card_link", Map.put(link, key, value))) == expected
    end

    assert :ok = validate(card(%{"tag" => "markdown", "content" => "[text](lark://example)"}))

    assert :ok =
             validate(
               card(%{
                 "tag" => "table",
                 "columns" => [%{"name" => "url"}],
                 "rows" => [%{"url" => nil, "resource_url" => "已删除"}]
               })
             )
  end
end
