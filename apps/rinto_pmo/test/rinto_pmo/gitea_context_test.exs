defmodule RintoPMO.GiteaContextTest do
  use ExUnit.Case, async: true

  alias RintoPMO.EventBus.{GiteaCard, GiteaContext}

  @base "https://git.example:8443/gitea"
  @repo @base <> "/Rinto/Build"
  @sha String.duplicate("abcdef1234", 4)

  test "new receipts preserve the supplied destinations without inferring paths" do
    url = "http://ci.internal:3000/runs/88?view=summary"
    context = normalize(put_in(body()["workflow_run"]["html_url"], url), :native)

    assert context["links"] == %{
             "repository" => @repo,
             "run" => url,
             "pr" => @repo <> "/pulls/35"
           }

    context = normalize(put_in(body()["workflow_run"]["html_url"], nil), :native)
    refute context["links"]["run"]
  end

  test "legacy v2 replay uses the historical link policy" do
    context = normalize(body())

    assert context["links"] == %{
             "repository" => @repo,
             "run" => @repo <> "/actions/runs/271",
             "commit" => @repo <> "/commit/" <> @sha,
             "pr" => @repo <> "/pulls/35"
           }

    for url <- [
          @repo <> "/actions/runs/42",
          @repo <> "/actions/runs/271/",
          @repo <> "/actions//runs/271",
          @repo <> "/actions/./runs/271",
          @repo <> "/actions/runs/271?next=other",
          @repo <> "/actions/runs/271#tab",
          @base <> "/Rinto/Build%2Factions/runs/271",
          @base <> "/Rinto/Build%252factions/runs/271",
          "https://git.example/gitea/Rinto/Build/actions/runs/271",
          "https://other.example:8443/gitea/Rinto/Build/actions/runs/271",
          "https://user@git.example:8443/gitea/Rinto/Build/actions/runs/271",
          "http://git.example:8443/gitea/Rinto/Build/actions/runs/271"
        ] do
      context = normalize(put_in(body()["workflow_run"]["html_url"], url))
      refute context["links"]["run"]
      assert context["links"]["repository"] == @repo
    end

    untrusted_repo = put_in(body()["repository"]["html_url"], @base <> "/Rinto/Other")
    assert %{"run" => _, "pr" => _} = normalize(untrusted_repo)["links"]
    refute normalize(untrusted_repo)["links"]["commit"]
    refute normalize(body(), nil)["links"]

    assert %{"prs" => [35], "links" => links} =
             normalize(put_in(body()["pull_request"]["html_url"], @repo <> "/pulls/36"))

    refute links["pr"]
  end

  test "normalizes optional field types and canonical instants, not guesses" do
    raw =
      body()
      |> put_in(["pull_request"], %{"number" => "35"})
      |> put_in(["workflow_run", "started_at"], "2026-12-03T23:14:00.0000002+08:00")
      |> put_in(["workflow_run", "head_branch"], %{"invalid" => "type"})
      |> put_in(["workflow_run", "display_title"], "  ")
      |> put_in(["sender", "login"], " a\u0000b ")

    context = normalize(raw)
    assert context["prs"] == [1, 2, 5, 8]
    assert context["head_sha"] == @sha
    assert context["started_at"] == "2026-12-03T15:14:00.000000Z"
    assert context["completed_at"] == "2026-12-03T15:16:34.000000Z"
    refute context["links"]["pr"]
    refute context["head_branch"]
    refute context["display_title"]
    refute context["sender_login"]

    for time <- [
          "0001-01-01T00:00:00Z",
          "1970-01-01T08:00:00+08:00",
          "2026-12-03T15:14:00",
          "2026-02-31T15:14:00Z"
        ] do
      refute normalize(put_in(raw["workflow_run"]["started_at"], time))["started_at"]
    end
  end

  test "renders no fabricated duration and does not treat native text as markup" do
    branch = String.duplicate("长", 300) <> "[链接](https://other.example)<at id=all>"
    raw = put_in(body()["workflow_run"]["head_branch"], branch)
    card = GiteaCard.render(payload(), normalize(raw))

    assert [%{text: %{tag: "plain_text", content: "Test"}} | _] = card.elements

    json = Jason.encode!(card)
    assert json =~ "2026-12-03 23:14 UTC+08:00 · 耗时 2 分 34 秒"
    assert json =~ String.duplicate("长", 300)
    assert json =~ "&#91;链接&#93;"
    assert json =~ "&#60;at id&#61;all&#62;"
    refute json =~ "(https://other.example)"
    refute json =~ "<at id=all>"

    for {completed, displayed} <- [
          {"2026-12-03T15:13:59Z", nil},
          {"2026-12-03T15:14:00Z", "耗时 0 秒"},
          {"2026-12-03T15:14:00.01Z", "耗时不足 1 秒"}
        ] do
      context = normalize(put_in(raw["workflow_run"]["completed_at"], completed))
      json = Jason.encode!(GiteaCard.render(payload(), context))
      if displayed, do: assert(json =~ displayed), else: refute(json =~ "耗时")
    end
  end

  test "the footer only offers buttons with trusted destinations" do
    run = @repo <> "/actions/runs/271"

    primary = %{
      tag: "button",
      type: "primary",
      text: %{tag: "plain_text", content: "查看运行"},
      url: run
    }

    secondary = %{
      tag: "button",
      type: "default",
      text: %{tag: "plain_text", content: "打开仓库"},
      url: @repo
    }

    for {links, expected} <- [
          {%{"run" => run, "repository" => @repo}, [primary, secondary]},
          {%{"run" => run}, [primary]},
          {%{"repository" => @repo}, [secondary]}
        ] do
      card = GiteaCard.render(payload(), %{"links" => links})
      assert List.last(card.elements) == %{tag: "action", actions: expected}
    end

    card = GiteaCard.render(payload(), %{})
    assert %{tag: "note", elements: [%{tag: "plain_text"}]} = List.last(card.elements)
  end

  test "each state has a distinct label, symbol and native template" do
    for {status, title, color} <- [
          {"in_progress", "◷ 已开始", "blue"},
          {"success", "✓ 成功", "green"},
          {"failure", "✕ 失败", "red"},
          {"cancelled", "⊖ 已取消", "orange"},
          {"skipped", "↠ 已跳过", "grey"}
        ] do
      content = "GITEA ACTIONS · " <> title

      assert %{header: %{title: %{content: ^content}, template: ^color}} =
               GiteaCard.render(%{payload() | "status" => status}, %{})
    end
  end

  defp payload do
    %{
      "repository" => "Rinto/Build",
      "workflow" => "Test",
      "run_id" => 271,
      "run_attempt" => 1,
      "status" => "success"
    }
  end

  defp body do
    %{
      "repository" => %{"html_url" => @repo},
      "workflow_run" => %{
        "html_url" => @repo <> "/actions/runs/271",
        "head_sha" => String.upcase(@sha),
        "event" => "pull_request",
        "run_number" => 42,
        "pull_requests" =>
          for(n <- [8, 2, 5, 2, 1], do: %{"number" => n, "url" => "https://example.com/api"}),
        "started_at" => "2026-12-03T15:14:00Z",
        "completed_at" => "2026-12-03T23:16:34+08:00"
      },
      "pull_request" => %{"number" => 35, "html_url" => @repo <> "/pulls/35"},
      "sender" => %{"login" => "test"}
    }
  end

  defp normalize(body, base \\ @base), do: GiteaContext.normalize(body, payload(), base)
end
