defmodule RintoPMO.MulticaChat.MessageTest do
  use ExUnit.Case, async: true

  alias RintoPMO.MulticaChat.Message
  alias RintoPMO.References

  @plan "018cccc4-7abf-7000-8000-000000000011"
  @other_plan "018cccc4-7abf-7000-8000-000000000012"

  test "replaces composer indices with canonical PMO links scoped to each send" do
    body = "What are the risks in [this plan](reference#0)?"

    assert {:ok, first} = Message.content(body, [%{"type" => "document", "id" => @plan}])
    assert {:ok, second} = Message.content(body, [%{"type" => "document", "id" => @other_plan}])

    assert first == "What are the risks in [this plan](rinto://document/#{@plan})?"
    assert {:ok, [%{reference: ref}]} = References.extract(first)
    assert References.id(ref) == @plan
    assert {:ok, [%{reference: ref}]} = References.extract(second)
    assert References.id(ref) == @other_plan
  end

  test "includes the page ref even if it has no inline mention" do
    assert {:ok, text} =
             Message.content("Summarize", [%{"type" => "project", "slug" => "my-work"}])

    assert text == "Summarize\n\n<rinto://project/my-work>"
    assert {:ok, [%{reference: ref}]} = References.extract(text)
    assert References.slug(ref) == "my-work"
  end

  test "refuses broken links and empty messages rather than losing the page context" do
    assert Message.content("[this](reference#2)", []) == {:error, :invalid_request}

    assert Message.content("test", [%{"type" => "project", "slug" => "not/a/slug"}]) ==
             {:error, :invalid_request}

    assert Message.content(" \n", []) == {:error, :invalid_request}
  end
end
