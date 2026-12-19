defmodule RintoPMO.References.WebConvertTest do
  use ExUnit.Case, async: true

  alias RintoPMO.References.Web

  @origin "https://pmo.example.test:8443"
  @fixture Path.expand("../../../../../test_support/stable-reference-v1.json", __DIR__)

  test "converts all six fixture cases across uri, stable web_url and current_url without requires_tool" do
    %{"origin" => @origin, "cases" => cases} = @fixture |> File.read!() |> JSON.decode!()
    assert length(cases) == 6

    for entry <- cases do
      refute Map.has_key?(entry, "requires_tool")

      expected = %{
        type: entry["type"],
        id: entry["id"],
        uri: entry["uri"],
        web_url: entry["web_url"]
      }

      for input <- [entry["uri"], entry["web_url"], entry["current_url"]] do
        assert {:ok, ^expected} = Web.convert(input)
      end

      assert {:ok, ^expected} = Web.convert(expected.uri)
      assert {:ok, ^expected} = Web.convert(expected.web_url)
    end
  end

  test "normalizes uppercase UUIDs and hosts and validates then discards parent document UUIDs" do
    id = "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c15"
    upper_id = String.upcase(id)
    wrong_parent = "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b9999"
    upper_parent = String.upcase(wrong_parent)
    upper_origin = "https://PMO.EXAMPLE.TEST:8443"

    for {type, page} <- [
          {"draft_book", "/draft-books/#{upper_id}"},
          {"requirement", "/requirements/#{upper_id}"},
          {"document", "/documents/#{upper_id}"},
          {"block", "/documents/#{upper_parent}?block=#{upper_id}"},
          {"annotation", "/documents/#{upper_parent}?annotation=#{upper_id}"},
          {"proposal", "/documents/#{upper_parent}/proposals/#{upper_id}"}
        ] do
      expected = %{
        type: type,
        id: id,
        uri: "rinto://#{type}/#{id}",
        web_url: "#{@origin}/r/#{type}/#{id}"
      }

      assert {:ok, ^expected} = Web.convert("rinto://#{type}/#{upper_id}")
      assert {:ok, ^expected} = Web.convert("#{upper_origin}/r/#{type}/#{upper_id}")
      assert {:ok, ^expected} = Web.convert("#{upper_origin}#{page}")
    end

    # Different valid parent UUID yields the exact same child pair; bad parent UUID is rejected.
    other_parent = "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b8888"

    for {type, valid_a, valid_b, bad_parent} <- [
          {"block", "#{@origin}/documents/#{wrong_parent}?block=#{id}",
           "#{@origin}/documents/#{other_parent}?block=#{id}",
           "#{@origin}/documents/not-a-uuid?block=#{id}"},
          {"annotation", "#{@origin}/documents/#{wrong_parent}?annotation=#{id}",
           "#{@origin}/documents/#{other_parent}?annotation=#{id}",
           "#{@origin}/documents/not-a-uuid?annotation=#{id}"},
          {"proposal", "#{@origin}/documents/#{wrong_parent}/proposals/#{id}",
           "#{@origin}/documents/#{other_parent}/proposals/#{id}",
           "#{@origin}/documents/not-a-uuid/proposals/#{id}"}
        ] do
      assert {:ok, %{type: ^type, id: ^id} = pair} = Web.convert(valid_a)
      assert {:ok, ^pair} = Web.convert(valid_b)
      assert {:error, :invalid_link_address} = Web.convert(bad_parent)
    end
  end

  test "distinguishes unsupported_link_type from invalid_link_address" do
    id = "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c15"
    doc = "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c10"

    for unsupported <- ~w(fact habit skill task attachment workset custom_kind) do
      assert {:error, :unsupported_link_type} = Web.convert("rinto://#{unsupported}/#{id}")
      assert {:error, :unsupported_link_type} = Web.convert("#{@origin}/r/#{unsupported}/#{id}")
    end

    for invalid <- [
          "",
          " ",
          id,
          "/r/document/#{id}",
          "http://pmo.example.test:8443/r/document/#{id}",
          "HTTPS://pmo.example.test:8443/r/document/#{id}",
          "RINTO://document/#{id}",
          " rinto://document/#{id}",
          "rinto://document/#{id} ",
          " https://pmo.example.test:8443/r/document/#{id}",
          "https://pmo.example.test:8443/r/document/#{id} ",
          "https://other.example.test:8443/r/document/#{id}",
          "https://pmo.example.test/r/document/#{id}",
          "https://user@pmo.example.test:8443/r/document/#{id}",
          "https://@pmo.example.test:8443/r/document/#{id}",
          "#{@origin}/r/document/#{id}#frag",
          "#{@origin}/r/document/#{id}#",
          "#{@origin}/r/document/#{id}?",
          "#{@origin}/r/document/#{id}?x=1",
          "#{@origin}/r/document/#{id}/",
          "#{@origin}//r/document/#{id}",
          "#{@origin}/%72/document/#{id}",
          "#{@origin}/a/../r/document/#{id}",
          "#{@origin}/r/Fact/#{id}",
          "#{@origin}/r/fact/bad-uuid",
          "#{@origin}/r/project/infra",
          "rinto://fact/bad-uuid",
          "rinto://fact/#{id}?view=full",
          "rinto://fact/#{id}#frag",
          "rinto://fact/#{id}/extra",
          "rinto://Fact/#{id}",
          "rinto://fact\n/#{id}",
          "rinto://attachment/#{id}.png",
          "rinto://document/#{id}/",
          "#{@origin}/documents/#{doc}?block=#{id}&annotation=#{id}",
          "#{@origin}/documents/#{doc}?block=#{id}&block=#{id}",
          "#{@origin}/documents/#{doc}?revision=#{id}",
          "#{@origin}/documents/#{doc}/review?proposal=#{id}",
          "#{@origin}/documents/#{doc}#notes",
          "#{@origin}/documents/#{doc}?view=other",
          "#{@origin}/draft-books/#{id}/prototypes/#{doc}",
          "#{@origin}/draft-books/#{id}/documents/#{doc}",
          "#{@origin}/requirements",
          "#{@origin}/facts?fact=#{id}",
          "#{@origin}/habits/#{id}",
          "#{@origin}/skills/#{id}"
        ] do
      assert {:error, :invalid_link_address} = Web.convert(invalid),
             "expected :invalid_link_address for #{inspect(invalid)}"
    end
  end
end
