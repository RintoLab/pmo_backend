defmodule RintoPMOWeb.MCP.HabitToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Knowledge.{Change, Fact, Facts, Habits}
  alias RintoPMO.Repo
  alias RintoPMOWeb.MCPHelpers

  @version "2026-07-28"
  @suffixes ~w(list show register propose_correction confirm reject bind_label unbind_label)
  @habit_names Enum.map(@suffixes, &"habit-#{&1}")
  @fact_names Enum.map(@suffixes, &"fact-#{&1}")

  setup %{current_actor: human}, do: {:ok, agent: insert(:multica_agent), owner: human}

  test "pending and rejected Habit revisions never replace the effective read", context do
    token = issue(context, @habit_names)
    assert tools(token) == Enum.sort(@habit_names)

    input = %{statement: "Lead with counterexamples", request_id: "register"}

    assert %{"habit_id" => id, "pending_revision_id" => first} =
             value(token, "habit-register", input)

    assert %{"habit_id" => ^id, "pending_revision_id" => ^first} =
             value(token, "habit-register", input)

    assert [] = value(token, "habit-list")
    assert_not_found(token, "habit-show", %{id: id})

    assert [%{"habit_id" => ^id, "revision_id" => ^first, "reviewable" => true}] =
             candidates("habit")

    assert %{
             "current_revision_id" => nil,
             "revisions" => [%{"revision_id" => ^first, "status" => "pending"}]
           } = value(token, "habit-show", %{id: id, include_revisions: true})

    assert value(token, "habit-confirm", review(id, first, nil)) ==
             %{"status" => "confirmed", "habit_id" => id, "revision_id" => first}

    assert %{
             "habit_id" => ^id,
             "revision_id" => ^first,
             "content_seq" => 1,
             "statement" => "Lead with counterexamples"
           } = effective = value(token, "habit-show", %{id: id})

    assert effective["labels"] == []
    listed = Map.delete(effective, "labels")
    assert [^listed] = value(token, "habit-list")
    assert [] = candidates("habit")

    assert %{"revision_id" => correction} =
             value(token, "habit-propose_correction", %{
               id: id,
               base_revision_id: first,
               request_id: "correct",
               statement: "Lead with the conclusion"
             })

    assert [
             %{
               "revision_id" => ^correction,
               "statement" => "Lead with the conclusion",
               "content_seq" => 2
             }
           ] =
             candidates("habit")

    assert [^listed] = value(token, "habit-list")

    assert value(token, "habit-reject", target(id, correction)) ==
             %{"status" => "rejected", "habit_id" => id, "revision_id" => correction}

    assert %{current_revision_id: ^first, pending_revision_id: nil} = Repo.get!(Fact, id)

    assert [] = candidates("habit")

    assert [%{"revision_id" => ^correction, "status" => "rejected", "reviewable" => false}] =
             candidates("habit", %{status: "rejected"})

    assert [^listed] = value(token, "habit-list")
    assert ^effective = value(token, "habit-show", %{id: id})
  end

  test "a rejected initial Habit can be resubmitted without a subject", context do
    token = issue(context, @habit_names)

    assert %{"habit_id" => id, "pending_revision_id" => first} =
             value(token, "habit-register", %{
               subject: "Do not inherit",
               statement: "Old statement",
               request_id: "register"
             })

    assert %{"status" => "rejected"} = value(token, "habit-reject", target(id, first))

    correction = %{id: id, base_revision_id: nil, request_id: "retry", statement: "New statement"}

    assert %{"error" => %{"code" => -32_602}} =
             call(token, "habit-propose_correction", Map.delete(correction, :statement))

    assert %{"error" => %{"code" => -32_602}} =
             call(token, "habit-propose_correction", Map.put(correction, :type, "fact"))

    assert %{"revision_id" => second} = value(token, "habit-propose_correction", correction)

    assert [%{"revision_id" => ^second, "subject" => "", "statement" => "New statement"}] =
             candidates("habit")

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => conflict}]}} =
             call(token, "habit-confirm", review(id, first, nil))

    assert conflict =~ "409 (habit_revision_conflict)"
    refute conflict =~ "current_revision_id"
    refute conflict =~ "pending_revision_id"
    refute conflict =~ second
    assert %{current_revision_id: nil, pending_revision_id: ^second} = Repo.get!(Fact, id)

    assert value(token, "habit-confirm", review(id, second, nil)) ==
             %{"status" => "confirmed", "habit_id" => id, "revision_id" => second}

    assert Repo.get!(Fact, id).current_revision_id == second
  end

  test "decision-only Habit credentials cannot see replacement pointers or sequences", context do
    token = issue(context, @habit_names)
    confirmer = issue(context, ["habit-confirm"])
    rejecter = issue(context, ["habit-reject"])

    assert %{"habit_id" => id, "pending_revision_id" => first} =
             value(token, "habit-register", %{statement: "First", request_id: "no-read"})

    assert value(confirmer, "habit-confirm", review(id, first, nil)) ==
             %{"habit_id" => id, "revision_id" => first, "status" => "confirmed"}

    assert %{"revision_id" => later} =
             value(token, "habit-propose_correction", %{
               id: id,
               base_revision_id: first,
               request_id: "later",
               statement: "Later"
             })

    assert value(confirmer, "habit-confirm", review(id, first, nil)) ==
             %{"habit_id" => id, "revision_id" => first, "status" => "already_processed"}

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]} = result} =
             call(rejecter, "habit-reject", target(id, first))

    assert text =~ "409 (habit_revision_conflict)"
    encoded = Jason.encode!(result)

    for secret <- [later, "content_seq", "pending_revision_id", "current_revision_id"] do
      refute encoded =~ secret
    end

    assert %{current_revision_id: ^first, pending_revision_id: ^later} = Repo.get!(Fact, id)

    assert [%{action: "corrected"}, %{action: "confirmed"}, %{action: "created"}] =
             Change.list(:habit, id)
  end

  test "a Fact-only credential neither discovers nor dispatches any Habit operation", context do
    token = issue(context, @fact_names)
    assert tools(token) == Enum.sort(@fact_names)

    id = UUIDv7.generate()
    rev = UUIDv7.generate()

    for {operation, args} <- [
          {"list", %{}},
          {"show", %{id: id}},
          {"list_candidates", %{}},
          {"register", %{statement: "Preference", request_id: "register"}},
          {"propose_correction", %{id: id, base_revision_id: rev, request_id: "edit"}},
          {"confirm", review(id, rev, nil)},
          {"reject", target(id, rev)},
          {"bind_label", %{id: id, label_id: id}},
          {"unbind_label", %{id: id, label_id: id}}
        ] do
      assert %{
               "error" => %{
                 "code" => -32_602,
                 "data" => %{"fastestmcp" => %{"code" => "not_found"}}
               }
             } = call(token, "habit-#{operation}", args)
    end
  end

  test "dual grants still isolate Habit and Fact IDs, revisions and label bindings", context do
    token = issue(context, @fact_names ++ @habit_names)
    assert tools(token) == Enum.sort(@fact_names ++ @habit_names)

    for kind <- ["fact", "habit"] do
      assert %{
               "error" => %{
                 "code" => -32_602,
                 "data" => %{"fastestmcp" => %{"code" => "not_found"}}
               }
             } =
               call(token, "#{kind}-list_candidates", %{})
    end

    assert {:ok, label} = RintoPMO.PropertyFixture.label("topic", "typed")
    input = %{subject: "Subject", statement: "Statement", request_id: "same-key"}

    assert %{"habit_id" => habit, "pending_revision_id" => hr} =
             value(token, "habit-register", input)

    assert %{"fact_id" => fact, "pending_revision_id" => fr} =
             value(token, "fact-register", input)

    refute habit == fact

    for {prefix, key, id, rev, other_id, other_rev} <- [
          {"habit", "habit_id", habit, hr, fact, fr},
          {"fact", "fact_id", fact, fr, habit, hr}
        ] do
      # The other type may still be pending or already confirmed; either way its ID cannot be used.
      assert [%{^key => ^id, "revision_id" => ^rev}] = candidates(prefix)
      assert_not_found(token, "#{prefix}-show", %{id: other_id, include_revisions: true})
      assert_not_found(token, "#{prefix}-confirm", review(other_id, other_rev, nil))
      assert_not_found(token, "#{prefix}-reject", target(other_id, other_rev))
      assert_not_found(token, "#{prefix}-confirm", review(id, other_rev, nil))
      assert_not_found(token, "#{prefix}-reject", target(id, other_rev))

      assert value(token, "#{prefix}-confirm", review(id, rev, nil)) ==
               %{"status" => "confirmed", "#{prefix}_id" => id, "revision_id" => rev}

      assert Repo.get!(Fact, id).current_revision_id == rev
    end

    for {prefix, key, id, other_id, other_rev} <- [
          {"habit", "habit_id", habit, fact, fr},
          {"fact", "fact_id", fact, habit, hr}
        ] do
      other_prefix = if prefix == "habit", do: "fact", else: "habit"
      binding = %{id: id, label_id: label.id}
      cross_binding = %{binding | id: other_id}
      filter = %{label_ids: [label.id]}

      assert [%{^key => ^id}] = value(token, "#{prefix}-list")
      assert_not_found(token, "#{prefix}-show", %{id: other_id})

      assert_not_found(token, "#{prefix}-propose_correction", %{
        id: other_id,
        base_revision_id: other_rev,
        statement: "Wrong type",
        request_id: "cross-correction"
      })

      assert_not_found(token, "#{prefix}-bind_label", cross_binding)
      assert [] = value(token, "#{other_prefix}-list", filter)
      assert %{"id" => label_id} = value(token, "#{prefix}-bind_label", binding)
      assert label_id == label.id

      assert [%{^key => ^id, "labels" => [%{"id" => ^label_id}]}] =
               value(token, "#{prefix}-list", Map.put(filter, :view, "full"))

      assert_not_found(token, "#{other_prefix}-unbind_label", binding)
      assert [%{^key => ^id}] = value(token, "#{prefix}-list", filter)
      assert %{"unbound" => true} = value(token, "#{prefix}-unbind_label", binding)
      assert [] = value(token, "#{prefix}-list", filter)
    end
  end

  defp issue(%{owner: owner, agent: agent}, names) do
    assert {:ok, _, token} = MCPHelpers.issue(owner, agent.id, Enum.map(names, &"tool:#{&1}"))
    token
  end

  defp candidates(kind, filters \\ %{}) do
    context = if kind == "habit", do: Habits, else: Facts
    assert {:ok, rows} = context.list_candidates(filters)
    rows |> JSON.encode!() |> JSON.decode!()
  end

  defp tools(token) do
    assert %{"result" => %{"tools" => tools}} = rpc(token, "tools/list", %{})
    Enum.sort(Enum.map(tools, & &1["name"]))
  end

  defp target(id, rev), do: %{id: id, revision_id: rev}
  defp review(id, rev, base), do: Map.put(target(id, rev), :expected_current_revision_id, base)

  defp value(token, name, args \\ %{}) do
    assert %{"result" => %{"structuredContent" => value, "content" => [%{"text" => text}]}} =
             call(token, name, args)

    assert JSON.decode!(text) == value
    value
  end

  defp assert_not_found(token, name, args) do
    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             call(token, name, args)

    if String.ends_with?(name, "_label") do
      assert JSON.decode!(text) == %{"code" => "not_found"}
    else
      assert text =~ "404 (not_found)"
    end
  end

  defp call(token, name, arguments),
    do: rpc(token, "tools/call", %{name: name, arguments: arguments})

  defp rpc(token, method, params) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @version,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    body = %{jsonrpc: "2.0", id: 1, method: method, params: Map.put(params, "_meta", meta)}
    conn = build_conn()
    conn = if name = params[:name], do: put_req_header(conn, "mcp-name", name), else: conn

    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", method)
    |> post("/mcp", JSON.encode!(body))
    |> json_response(200)
  end
end
