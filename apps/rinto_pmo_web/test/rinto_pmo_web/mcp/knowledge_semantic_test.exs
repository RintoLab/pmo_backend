defmodule RintoPMOWeb.MCP.KnowledgeSemanticTest do
  use RintoPMOWeb.MCPHelpers, async: false

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.AIMock
  alias RintoPMO.Knowledge.{Fact, FactLabel, FactRevision, HabitIndex, HabitLabel, Label}
  alias RintoPMO.Repo
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  for kind <- [:fact, :habit] do
    @kind kind
    test "#{kind} prompt keeps all qualified semantic results including the second rerank batch" do
      label = Repo.insert!(%Label{name: "topic", value: "target"}).id
      for index <- 1..51, do: stored(@kind, "good #{index}", label, vector())
      stored(@kind, "threshold-match", label, vector())
      stored(@kind, "weak score", label, vector())
      stored(@kind, "cosine-excluded", label, vector(0.0, 1.0))
      stored(@kind, "unbound outside label", nil, nil)
      tool = "#{@kind}_skill_read"

      assert {:ok, %{count: 54}} = call(All, tool, %{"label_id" => label})

      for invalid <- [%{"limit" => 50}, %{"confirmed" => false}, %{"archived" => true}] do
        assert {:error, %FastestMCP.Error{code: :invalid_params}} = call(All, tool, invalid)
      end

      expect_rank(2)

      assert {:ok, %{markdown: markdown, count: 52, byte_length: length}} =
               call(All, tool, %{"label_id" => label, "q" => "check"})

      assert byte_size(markdown) == length
      assert markdown =~ "threshold-match"
      assert markdown =~ "good 51"
      refute markdown =~ "weak score"
      refute markdown =~ "cosine-excluded"
      refute markdown =~ "unbound outside label"

      # If any batch fails, even successful preceding batches cannot leak into a partial result.
      expect(AIMock, :embed_query, fn "check" -> {:ok, vector()} end)
      expect(AIMock, :rerank, fn "check", batch -> scores(batch) end)
      expect(AIMock, :rerank, fn "check", _batch -> {:error, {:http, 503, "fixture"}} end)
      assert refusal!(call(All, tool, %{"label_id" => label, "q" => "check"})) =~ "ai_unavailable"

      config = Application.fetch_env!(:rinto_pmo_web, KnowledgeAPI)
      on_exit(fn -> Application.put_env(:rinto_pmo_web, KnowledgeAPI, config) end)

      Application.put_env(
        :rinto_pmo_web,
        KnowledgeAPI,
        Keyword.put(config, :skill_client_bytes, 100)
      )

      expect_rank(2)
      error = refusal!(call(All, tool, %{"label_id" => label, "q" => "check"}))
      assert error =~ "skill_too_large"
      assert error =~ "available_bytes: 100"
    end
  end

  for kind <- [:fact, :habit] do
    @kind kind
    test "#{kind}_list returns every qualified record in the effective view" do
      label = Repo.insert!(%Label{name: "topic", value: "target"}).id
      for i <- 1..51, do: stored(@kind, "good #{i}", label, vector())
      edge = stored(@kind, "threshold-match", label, vector())
      stored(@kind, "weak score", label, vector())
      stored(@kind, "cosine-excluded", label, vector(0.0, 1.0))
      stored(@kind, "unbound outside label", nil, nil)

      tool = "#{@kind}_list"
      no_query = %{"label_id" => label, "view" => "effective"}
      with_query = %{"label_id" => label, "q" => "check"}
      assert {:ok, %{records: plain}} = call(All, tool, no_query)
      assert length(plain) == 54

      assert Enum.map(plain, &record_text/1) ==
               Enum.map(1..51, &"good #{&1}") ++
                 ["threshold-match", "weak score", "cosine-excluded"]

      for invalid <- [
            Map.put(with_query, "view", "management"),
            Map.put(no_query, "confirmed", false),
            Map.put(with_query, "archived", true)
          ] do
        assert refusal!(call(All, tool, invalid)) =~ "validation_error"
      end

      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(All, tool, Map.put(with_query, "limit", 50))

      expect_rank(2)
      assert {:ok, %{records: ranked}} = call(All, tool, with_query)
      assert length(ranked) == 52
      assert List.last(ranked).id == edge.id
      expected = plain |> Enum.take(51) |> Enum.sort_by(& &1.id)
      assert ranked == expected ++ [Enum.at(plain, 51)]

      expect(AIMock, :embed_query, fn "check" -> {:ok, vector()} end)
      expect(AIMock, :rerank, fn "check", batch -> scores(batch) end)
      expect(AIMock, :rerank, fn "check", _batch -> {:error, {:http, 503, "fixture"}} end)
      assert refusal!(call(All, tool, with_query)) =~ "ai_unavailable"

      config = Application.fetch_env!(:rinto_pmo_web, KnowledgeAPI)
      on_exit(fn -> Application.put_env(:rinto_pmo_web, KnowledgeAPI, config) end)

      Application.put_env(
        :rinto_pmo_web,
        KnowledgeAPI,
        Keyword.put(config, :skill_client_bytes, 100)
      )

      error = refusal!(call(All, tool, no_query))
      assert error =~ "knowledge_result_too_large"
      assert error =~ "available_bytes: 100"
    end
  end

  test "a stale or unindexed candidate is reported, not silently dropped" do
    %{id: id} = stored(:habit, "current", nil, nil)
    assert refusal!(call(All, "habit_list", %{"q" => "check"})) =~ "habit_index_updating"

    id
    |> current_revision()
    |> Ecto.Changeset.change(embedding: Pgvector.new(vector()))
    |> Repo.update!()

    expect(AIMock, :embed_query, fn "check" -> {:ok, vector()} end)

    auth = caller()

    expect(AIMock, :rerank, fn "check", ["current"] = batch ->
      assert {:ok, [%{archived: true}]} = call(All, "habit_archive", %{"ids" => [id]}, auth)
      scores(batch)
    end)

    assert refusal!(call(All, "habit_list", %{"q" => "check"})) =~ "habit_index_updating"
  end

  test "a late habit index job cannot attach a former generation's vector" do
    %{id: id} = stored(:habit, "H1", nil, nil)
    auth = caller()

    expect(AIMock, :embed_documents, fn ["H1"] ->
      assert {:ok, %{content_seq: 2}} =
               call(
                 All,
                 "habit_update",
                 %{
                   "id" => id,
                   "body" => "H2",
                   "expected_content_seq" => 1
                 },
                 auth
               )

      assert {:ok, %{confirmed: true}} =
               call(All, "habit_confirm", %{"id" => id, "expected_content_seq" => 2}, auth)

      {:ok, [vector()]}
    end)

    assert :done = HabitIndex.fill()
    assert %{habit_content_seq: 2, embedding: nil} = current_revision(id)
    assert refusal!(call(All, "habit_search", %{"q" => "check"})) =~ "habit_index_updating"

    expect(AIMock, :embed_documents, fn ["H2"] -> {:ok, [vector()]} end)
    assert :done = HabitIndex.fill()
    expect_rank(1)

    assert {:ok, [%{habit_id: ^id, content_seq: 2, body: "H2"}]} =
             call(All, "habit_search", %{"q" => "check"})
  end

  defp record_text(%{body: body}), do: body
  defp record_text(%{statement: statement}), do: statement

  defp expect_rank(batches) do
    expect(AIMock, :embed_query, fn "check" -> {:ok, vector()} end)
    expect(AIMock, :rerank, batches, fn "check", batch -> scores(batch) end)
  end

  defp scores(batch) do
    assert length(batch) <= 50
    refute Enum.any?(batch, &String.contains?(&1, "cosine-excluded"))
    refute Enum.any?(batch, &String.contains?(&1, "unbound outside label"))

    {:ok,
     Enum.with_index(batch, fn body, index ->
       score =
         cond do
           String.contains?(body, "weak score") -> 0.49
           String.contains?(body, "threshold-match") -> 0.50
           true -> 0.9
         end

       %{index: index, score: score}
     end)}
  end

  defp current_revision(id), do: Repo.get!(FactRevision, Repo.get!(Fact, id).current_revision_id)

  defp stored(type, text, label, vec) do
    now = DateTime.utc_now()

    fact =
      Repo.insert!(%Fact{
        type: type,
        habit_content_seq: if(type == :habit, do: 1),
        actor_id: insert(:multica_agent).id,
        registered_at: now,
        registered_via: %{}
      })

    revision =
      Repo.insert!(%FactRevision{
        fact_id: fact.id,
        subject: if(type == :habit, do: "", else: "Example"),
        habit_content_seq: if(type == :habit, do: 1),
        statement: text,
        proposed_at: now,
        proposed_via: %{},
        status: :confirmed,
        reviewed_at: now,
        embedding: pgvector(vec)
      })

    case {type, label} do
      {_, nil} -> :ok
      {:fact, label} -> Repo.insert!(%FactLabel{fact_id: fact.id, label_id: label})
      {:habit, label} -> Repo.insert!(%HabitLabel{habit_id: fact.id, label_id: label})
    end

    fact |> Ecto.Changeset.change(current_revision_id: revision.id) |> Repo.update!()
  end

  defp pgvector(nil), do: nil
  defp pgvector(vec), do: Pgvector.new(vec)
  defp vector(x \\ 1.0, y \\ 0.0), do: [x, y | List.duplicate(0.0, 1_022)]
end
